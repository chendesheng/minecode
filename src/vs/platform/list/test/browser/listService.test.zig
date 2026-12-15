// Tests of the port of ListService in src/vs/platform/list/browser/listService.ts.
const std = @import("std");
const ui = @import("ui");
const mod = @import("../../browser/listService.zig");
const contextkey = @import("../../../contextkey/common/contextkey.zig");
const table_mod = @import("../../../../base/browser/ui/table/tableWidget.zig");

const NoopList = struct {
    selected: bool = false,
    count: usize = 0,
    multiple_selection_support: bool = true,
    selection_navigation: bool = false,
    supports_find: bool = true,
    boundary: mod.ListScrollBoundary = .none,
    focus: mod.ListFocus,

    fn init(allocator: std.mem.Allocator, selected: bool) NoopList {
        return .{ .selected = selected, .focus = mod.ListFocus.init(allocator) };
    }

    fn deinit(self: *NoopList) void {
        self.focus.deinit();
    }

    fn run(_: *anyopaque, _: mod.Navigation) !void {}

    fn hasSelection(context: *anyopaque) bool {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.selected;
    }

    fn countSelection(context: *anyopaque) usize {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.count;
    }

    fn getBoundary(context: *anyopaque) mod.ListScrollBoundary {
        const self: *NoopList = @ptrCast(@alignCast(context));
        return self.boundary;
    }
};

test "ListService remembers last focused list across blur and forgets disposed widget" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = mod.ListFocus.init(std.testing.allocator);
    defer first.deinit();
    var second = mod.ListFocus.init(std.testing.allocator);
    const noop = struct {
        fn run(_: *anyopaque, _: mod.Navigation) !void {}
    }.run;
    try service.register(.{ .context = &first, .focus = &first, .run = noop });
    try service.register(.{ .context = &second, .focus = &second, .run = noop });
    try std.testing.expect(service.lastFocusedList() == null);
    first.setFocused(true);
    first.setFocused(false);
    try std.testing.expect(service.lastFocusedList().?.focus == &first);
    second.setFocused(true);
    try std.testing.expect(service.lastFocusedList().?.focus == &second);
    second.deinit();
    try std.testing.expect(service.lastFocusedList() == null);
}

test "ListService notifies focus changes for registered list focus handles" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = mod.ListFocus.init(std.testing.allocator);
    defer first.deinit();
    var changes: usize = 0;
    const Counter = struct {
        fn changed(_: void, count: *usize) !void {
            count.* += 1;
        }
    };
    const listener = try service.on_did_change_focus.listen(&changes, Counter.changed);
    defer service.on_did_change_focus.unlisten(listener);
    const noop = struct {
        fn run(_: *anyopaque, _: mod.Navigation) !void {}
    }.run;
    try service.register(.{ .context = &first, .focus = &first, .run = noop });
    first.setFocused(true);
    first.setFocused(true);
    first.setFocused(false);
    try std.testing.expectEqual(@as(usize, 2), changes);
    try std.testing.expect(service.lastFocusedList().?.focus == &first);
}

test "WorkbenchList evaluates listHasSelectionOrFocus from selection and focus" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var first = NoopList.init(std.testing.allocator, false);
    defer first.deinit();
    var second = NoopList.init(std.testing.allocator, true);
    defer second.deinit();
    try service.register(.{
        .context = &first,
        .focus = &first.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
    });
    try service.register(.{
        .context = &second,
        .focus = &second.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
    });

    try std.testing.expect(!service.hasSelectionOrFocus());
    first.focus.setFocused(true);
    try std.testing.expect(service.hasSelectionOrFocus());
    first.focus.setFocused(false);
    try std.testing.expect(!service.hasSelectionOrFocus());

    first.selected = true;
    try std.testing.expect(service.hasSelectionOrFocus());
    second.focus.setFocused(true);
    second.selected = false;
    try std.testing.expect(service.hasSelectionOrFocus());
    second.focus.setFocused(false);
    try std.testing.expect(!service.hasSelectionOrFocus());
    first.focus.setFocused(true);
    first.focus.setFocused(false);
    try std.testing.expect(service.hasSelectionOrFocus());
}

test "WorkbenchList selection changes notify the list service" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var list = NoopList.init(std.testing.allocator, false);
    defer list.deinit();
    var changes: usize = 0;
    const Counter = struct {
        fn changed(_: void, count: *usize) !void {
            count.* += 1;
        }
    };
    const listener = try service.on_did_change_selection.listen(&changes, Counter.changed);
    defer service.on_did_change_selection.unlisten(listener);
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
        .has_selection = NoopList.hasSelection,
    });
    try std.testing.expect(!service.hasSelectionOrFocus());
    list.focus.setFocused(true);
    try std.testing.expect(service.hasSelectionOrFocus());
    try std.testing.expectEqual(@as(usize, 0), changes);
    list.selected = true;
    list.focus.notifySelectionChanged();
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expect(service.hasSelectionOrFocus());
    list.focus.setFocused(false);
    try std.testing.expect(service.hasSelectionOrFocus());
    list.selected = false;
    list.focus.notifySelectionChanged();
    try std.testing.expectEqual(@as(usize, 2), changes);
    try std.testing.expect(!service.hasSelectionOrFocus());
}

test "WorkbenchList exposes double and multi selection state plus list options" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    try std.testing.expectEqual(@as(usize, 0), service.selectionCount());
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    try std.testing.expect(service.supportsMultiselect());
    try std.testing.expect(!service.selectionNavigation());

    var list = NoopList.init(std.testing.allocator, false);
    defer list.deinit();
    list.multiple_selection_support = true;
    list.selection_navigation = true;
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
        .selection_count = NoopList.countSelection,
        .multiple_selection_support = list.multiple_selection_support,
        .selection_navigation = list.selection_navigation,
    });
    list.focus.setFocused(true);
    try std.testing.expectEqual(@as(usize, 0), service.selectionCount());
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    try std.testing.expect(service.supportsMultiselect());
    try std.testing.expect(service.selectionNavigation());

    list.count = 1;
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    list.count = 2;
    try std.testing.expect(service.hasDoubleSelection());
    try std.testing.expect(service.hasMultiSelection());
    try std.testing.expect(service.hasSelectionOrFocus());
    list.count = 3;
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(service.hasMultiSelection());

    var single = NoopList.init(std.testing.allocator, false);
    defer single.deinit();
    single.count = 1;
    single.multiple_selection_support = false;
    single.selection_navigation = false;
    try service.register(.{
        .context = &single,
        .focus = &single.focus,
        .run = NoopList.run,
        .selection_count = NoopList.countSelection,
        .multiple_selection_support = single.multiple_selection_support,
        .selection_navigation = single.selection_navigation,
    });
    single.focus.setFocused(true);
    try std.testing.expectEqual(@as(usize, 1), service.selectionCount());
    try std.testing.expect(!service.hasDoubleSelection());
    try std.testing.expect(!service.hasMultiSelection());
    try std.testing.expect(!service.supportsMultiselect());
    try std.testing.expect(!service.selectionNavigation());
}

test "WorkbenchList scroll boundary metrics match the scroll observer threshold" {
    try std.testing.expectEqual(mod.ListScrollBoundary.both, mod.scrollBoundaryFor(0, 10, 10));
    try std.testing.expectEqual(mod.ListScrollBoundary.top, mod.scrollBoundaryFor(0, 10, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.bottom, mod.scrollBoundaryFor(6, 10, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.none, mod.scrollBoundaryFor(2, 10, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.both, mod.scrollBoundaryFor(0, 0, 4));
    try std.testing.expectEqual(mod.ListScrollBoundary.none, mod.scrollBoundaryFor(0.5, 10, 4));
}

test "WorkbenchList exposes scroll boundary and find support from the focused list" {
    var service = mod.ListService.init(std.testing.allocator);
    defer service.deinit();
    var list = NoopList.init(std.testing.allocator, false);
    defer list.deinit();
    list.boundary = .top;
    list.supports_find = false;
    try service.register(.{
        .context = &list,
        .focus = &list.focus,
        .run = NoopList.run,
        .scroll_boundary = NoopList.getBoundary,
        .supports_find = list.supports_find,
    });
    try std.testing.expectEqual(mod.ListScrollBoundary.none, service.scrollAtBoundary());
    try std.testing.expect(service.supportsFind());
    list.focus.setFocused(true);
    try std.testing.expectEqual(mod.ListScrollBoundary.top, service.scrollAtBoundary());
    try std.testing.expect(!service.supportsFind());
    list.boundary = .bottom;
    list.focus.notifyScrollChanged();
    try std.testing.expectEqual(mod.ListScrollBoundary.bottom, service.scrollAtBoundary());

    var keys = contextkey.ContextKeyService.init(std.testing.allocator);
    defer keys.deinit();
    const at = try keys.createKey("listScrollAtBoundary", .{ .string = "top" });
    try std.testing.expect(keys.contextMatchesRules(&mod.scroll_at_top_context_key));
    try std.testing.expect(!keys.contextMatchesRules(&mod.scroll_at_bottom_context_key));
    at.set(.{ .string = "both" });
    try std.testing.expect(keys.contextMatchesRules(&mod.scroll_at_top_context_key));
    try std.testing.expect(keys.contextMatchesRules(&mod.scroll_at_bottom_context_key));
    at.set(.{ .string = "none" });
    try std.testing.expect(!keys.contextMatchesRules(&mod.scroll_at_top_context_key));
    try std.testing.expect(!keys.contextMatchesRules(&mod.scroll_at_bottom_context_key));
}

var workbench_table_project_context: u8 = 0;
var workbench_table_template_context: u8 = 0;
var workbench_table_template_stub: u8 = 0;
var workbench_table_delegate_context: u8 = 0;

fn workbenchTableProject(_: *anyopaque, row: table_mod.Element) table_mod.Element {
    return row;
}

fn workbenchTableHeight(_: *anyopaque, _: table_mod.Element) f64 {
    return 1;
}

fn workbenchTableCellTemplate(_: *anyopaque, _: *ui.Node) anyerror!*anyopaque {
    return @ptrCast(&workbench_table_template_stub);
}

fn workbenchTableCellElement(
    _: *anyopaque,
    _: table_mod.Element,
    _: usize,
    _: *anyopaque,
    _: ui.RowDetails,
) anyerror!void {}

fn workbenchTableColumn() table_mod.TableColumn {
    return .{
        .label = "Row",
        .template_id = 7,
        .project_context = @ptrCast(&workbench_table_project_context),
        .project = workbenchTableProject,
        .minimum_width = 1,
        .weight = 1,
    };
}

test "WorkbenchTable registers focus, selection and navigation with ListService" {
    const allocator = std.testing.allocator;
    var service = mod.ListService.init(allocator);
    defer service.deinit();

    var table: *mod.WorkbenchTable = undefined;
    {
        const columns = [_]table_mod.TableColumn{workbenchTableColumn()};
        const renderers = [_]table_mod.TableRenderer{.{
            .context = @ptrCast(&workbench_table_template_context),
            .template_id = 7,
            .render_template = workbenchTableCellTemplate,
            .render_element = workbenchTableCellElement,
        }};
        table = try mod.WorkbenchTable.init(
            allocator,
            .{
                .context = @ptrCast(&workbench_table_delegate_context),
                .get_height = workbenchTableHeight,
                .header_row_height = 1,
            },
            &columns,
            &renderers,
            .{},
        );
        defer table.deinit();

        var rows = [_]u8{ 1, 2, 3 };
        const elements = [_]table_mod.Element{
            @ptrCast(&rows[0]),
            @ptrCast(&rows[1]),
            @ptrCast(&rows[2]),
        };
        try table.table.splice(0, 0, &elements);
        try table.attachList(&service);

        var selection_changes: usize = 0;
        const Counter = struct {
            fn changed(_: void, count: *usize) !void {
                count.* += 1;
            }
        };
        const listener = try service.on_did_change_selection.listen(&selection_changes, Counter.changed);
        defer service.on_did_change_selection.unlisten(listener);

        table.domFocus();
        try std.testing.expect(service.lastFocusedList().?.focus == &table.focus);
        try std.testing.expect(service.hasSelectionOrFocus());
        try std.testing.expect(service.supportsMultiselect());
        try std.testing.expect(!service.selectionNavigation());

        table.table.setSelection(&.{ 0, 2 });
        try std.testing.expectEqual(@as(usize, 1), selection_changes);
        try std.testing.expectEqual(@as(usize, 2), service.selectionCount());
        try std.testing.expect(service.hasDoubleSelection());
        try std.testing.expect(service.hasMultiSelection());

        var widget = table.workbenchWidget();
        try widget.run(widget.context, .focus_next);
        try std.testing.expectEqualSlices(usize, &.{1}, table.table.getSelection());

        try table.updateOptions(.{ .multiple_selection_support = false });
        try std.testing.expect(!service.supportsMultiselect());
        try std.testing.expect(!table.table.list.multiple_selection_support);
    }
    try std.testing.expect(service.lastFocusedList() == null);
}

test "WorkbenchTable selection navigation option is exposed at registration" {
    const allocator = std.testing.allocator;
    var service = mod.ListService.init(allocator);
    defer service.deinit();
    const columns = [_]table_mod.TableColumn{workbenchTableColumn()};
    const renderers = [_]table_mod.TableRenderer{.{
        .context = @ptrCast(&workbench_table_template_context),
        .template_id = 7,
        .render_template = workbenchTableCellTemplate,
        .render_element = workbenchTableCellElement,
    }};
    var table = try mod.WorkbenchTable.init(
        allocator,
        .{
            .context = @ptrCast(&workbench_table_delegate_context),
            .get_height = workbenchTableHeight,
            .header_row_height = 1,
        },
        &columns,
        &renderers,
        .{ .selection_navigation = true, .table = .{ .multiple_selection_support = false } },
    );
    defer table.deinit();
    try table.attachList(&service);
    table.domFocus();
    try std.testing.expect(service.selectionNavigation());
    try std.testing.expect(!service.supportsMultiselect());
}
