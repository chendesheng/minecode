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
const scroll_boundary_none = contextkey.Expr{ .Equals = .{ .key = "listScrollAtBoundary", .value = .{ .string = "none" } } };
const scroll_boundary_top = contextkey.Expr{ .Equals = .{ .key = "listScrollAtBoundary", .value = .{ .string = "top" } } };
const scroll_boundary_bottom = contextkey.Expr{ .Equals = .{ .key = "listScrollAtBoundary", .value = .{ .string = "bottom" } } };
const scroll_boundary_both = contextkey.Expr{ .Equals = .{ .key = "listScrollAtBoundary", .value = .{ .string = "both" } } };
const scroll_not_at_top = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{ &scroll_boundary_none, &scroll_boundary_bottom }) };
const scroll_not_at_bottom = contextkey.Expr{ .Or = @constCast(&[_]*const contextkey.Expr{ &scroll_boundary_none, &scroll_boundary_top }) };
const scroll_up_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &list_focus, &scroll_not_at_top }) };
const scroll_down_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &list_focus, &scroll_not_at_bottom }) };
const sticky_scroll_focused = contextkey.Expr{ .Defined = "treestickyScrollFocused" };
const supports_find = contextkey.Expr{ .Defined = "listSupportsFind" };
const find_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &list_focus, &supports_find }) };
const tree_find_open = contextkey.Expr{ .Defined = "treeFindOpen" };
const close_find_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &list_focus, &tree_find_open }) };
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
const expand_selection_down_binding: keybindings.IKeybindingRule = .{
    .id = "list.expandSelectionDown",
    .weight = list_weight,
    .when = &select_all_when,
    .bindings = .{ .primary = key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.DownArrow) },
};
const expand_selection_up_binding: keybindings.IKeybindingRule = .{
    .id = "list.expandSelectionUp",
    .weight = list_weight,
    .when = &select_all_when,
    .bindings = .{ .primary = key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.UpArrow) },
};
const toggle_selection_binding: keybindings.IKeybindingRule = .{
    .id = "list.toggleSelection",
    .weight = list_weight,
    .when = &list_focus,
    .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Enter) },
};
const scroll_up_binding: keybindings.IKeybindingRule = .{
    .id = "list.scrollUp",
    .weight = list_weight,
    .when = &scroll_up_when,
    .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.UpArrow) },
};
const scroll_down_binding: keybindings.IKeybindingRule = .{
    .id = "list.scrollDown",
    .weight = list_weight,
    .when = &scroll_down_when,
    .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.DownArrow) },
};
const show_hover_binding: keybindings.IKeybindingRule = .{
    .id = "list.showHover",
    .weight = list_weight,
    .when = &list_focus,
    .bindings = .{ .primary = key_codes.KeyChord(
        key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK),
        key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyI),
    ) },
};
const sticky_scroll_collapse_binding: keybindings.IKeybindingRule = .{
    .id = "list.stickyScroll.collapse",
    .weight = list_weight + 50,
    .when = &sticky_scroll_focused,
    .bindings = .{
        .primary = @backingInt(key_codes.KeyCode.LeftArrow),
        .mac = .{
            .primary = @backingInt(key_codes.KeyCode.LeftArrow),
            .secondary = &.{key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.UpArrow)},
        },
    },
};
const sticky_scroll_select_binding: keybindings.IKeybindingRule = .{
    .id = "list.stickyScrollselect",
    .weight = list_weight + 50,
    .when = &sticky_scroll_focused,
    .bindings = .{
        .primary = @backingInt(key_codes.KeyCode.Enter),
        .mac = .{
            .primary = @backingInt(key_codes.KeyCode.Enter),
            .secondary = &.{key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.DownArrow)},
        },
    },
};
const sticky_scroll_toggle_expand_binding: keybindings.IKeybindingRule = .{
    .id = "list.stickyScrolltoggleExpand",
    .weight = list_weight + 50,
    .when = &sticky_scroll_focused,
    .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Space) },
};
const find_binding: keybindings.IKeybindingRule = .{
    .id = "list.find",
    .weight = list_weight,
    .when = &find_when,
    .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyF),
        .secondary = &.{@backingInt(key_codes.KeyCode.F3)},
    },
};
const close_find_binding: keybindings.IKeybindingRule = .{
    .id = "list.closeFind",
    .weight = list_weight,
    .when = &close_find_when,
    .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) },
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
        .command = .{ .id = "list.expandSelectionDown", .title = "Expand Selection Down", .category = "List", .precondition = &select_all_when },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = expandSelectionDownList,
        .keybindings = &.{expand_selection_down_binding},
    },
    .{
        .command = .{ .id = "list.expandSelectionUp", .title = "Expand Selection Up", .category = "List", .precondition = &select_all_when },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = expandSelectionUpList,
        .keybindings = &.{expand_selection_up_binding},
    },
    .{
        .command = .{ .id = "list.toggleSelection", .title = "Toggle Selection", .category = "List", .precondition = &list_focus },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggleSelectionList,
        .keybindings = &.{toggle_selection_binding},
    },
    .{
        .command = .{ .id = "list.showHover", .title = "Show Hover", .category = "List", .precondition = &list_focus },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = showHoverList,
        .keybindings = &.{show_hover_binding},
    },
    .{
        .command = .{ .id = "list.scrollUp", .title = "Scroll Up", .category = "List", .precondition = &scroll_up_when },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = scrollUpList,
        .keybindings = &.{scroll_up_binding},
    },
    .{
        .command = .{ .id = "list.scrollDown", .title = "Scroll Down", .category = "List", .precondition = &scroll_down_when },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = scrollDownList,
        .keybindings = &.{scroll_down_binding},
    },
    .{
        .command = .{ .id = "list.scrollLeft", .title = "Scroll Left", .category = "List", .precondition = &list_focus },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = scrollLeftList,
    },
    .{
        .command = .{ .id = "list.scrollRight", .title = "Scroll Right", .category = "List", .precondition = &list_focus },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = scrollRightList,
    },
    .{
        .command = .{ .id = "list.stickyScroll.collapse", .title = "Collapse Sticky Scroll", .category = "List", .precondition = &sticky_scroll_focused },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = stickyScrollCollapseList,
        .keybindings = &.{sticky_scroll_collapse_binding},
    },
    .{
        .command = .{ .id = "list.stickyScrollselect", .title = "Select Sticky Scroll", .category = "List", .precondition = &sticky_scroll_focused },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = stickyScrollSelectList,
        .keybindings = &.{sticky_scroll_select_binding},
    },
    .{
        .command = .{ .id = "list.stickyScrolltoggleExpand", .title = "Toggle Sticky Scroll Expand", .category = "List", .precondition = &sticky_scroll_focused },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = stickyScrollToggleExpandList,
        .keybindings = &.{sticky_scroll_toggle_expand_binding},
    },
    .{
        .command = .{ .id = "list.find", .title = "Find", .category = "List", .precondition = &find_when },
        .context = @constCast(&{}),
        .run_fn = findInList,
        .keybindings = &.{find_binding},
    },
    .{
        .command = .{ .id = "list.closeFind", .title = "Close Find", .category = "List", .precondition = &close_find_when },
        .context = @constCast(&{}),
        .run_fn = closeFindInList,
        .keybindings = &.{close_find_binding},
    },
    .{
        .command = .{ .id = "list.toggleFindMode", .title = "Toggle Find Mode", .category = "List" },
        .context = @constCast(&{}),
        .run_fn = toggleFindModeInList,
    },
    .{
        .command = .{ .id = "list.toggleFindMatchType", .title = "Toggle Find Match Type", .category = "List" },
        .context = @constCast(&{}),
        .run_fn = toggleFindMatchTypeInList,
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

fn expandSelectionDownList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    try service.expandSelection(.down);
}

fn expandSelectionUpList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    try service.expandSelection(.up);
}

fn toggleSelectionList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    service.toggleSelection();
}

fn showHoverList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (widget.show_hover) |show_hover| show_hover(widget.context);
}

fn scrollUpList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    lists.ListService.widgetSetScrollTop(widget, lists.ListService.widgetScrollTop(widget) - 10);
}

fn scrollDownList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    lists.ListService.widgetSetScrollTop(widget, lists.ListService.widgetScrollTop(widget) + 10);
}

fn scrollLeftList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    lists.ListService.widgetSetScrollLeft(widget, lists.ListService.widgetScrollLeft(widget) -| 10);
}

fn scrollRightList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    lists.ListService.widgetSetScrollLeft(widget, lists.ListService.widgetScrollLeft(widget) + 10);
}

fn stickyScrollCollapseList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (widget.sticky_scroll_collapse) |collapse| collapse(widget.context);
}

fn stickyScrollSelectList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (widget.sticky_scroll_select) |select| select(widget.context);
}

fn stickyScrollToggleExpandList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (widget.sticky_scroll_toggle_expand) |toggle_expand| toggle_expand(widget.context);
}

fn findInList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (!widget.supports_find) return;
    const tree_find = widget.tree_find orelse return;
    tree_find.open(tree_find.context);
    widget.focus.notifySelectionChanged();
}

fn closeFindInList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    const tree_find = widget.tree_find orelse return;
    tree_find.close(tree_find.context);
    widget.focus.notifySelectionChanged();
}

fn toggleFindModeInList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    const tree_find = widget.tree_find orelse return;
    tree_find.toggle_mode(tree_find.context);
    widget.focus.notifySelectionChanged();
}

fn toggleFindMatchTypeInList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    const tree_find = widget.tree_find orelse return;
    tree_find.toggle_match_type(tree_find.context);
    widget.focus.notifySelectionChanged();
}

fn toggleStickyScroll(_: *anyopaque, accessor: ServicesAccessor) !void {
    const configuration = @import("../../../platform/configuration/common/configuration.zig");
    const config = try accessor.get(configuration.configuration_service_id);
    const key = "workbench.tree.enableStickyScroll";
    try config.requestUpdateValue(key, .{ .bool = !config.getBool(key, true) }, .USER);
}
