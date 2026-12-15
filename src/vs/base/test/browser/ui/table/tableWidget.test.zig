// Focused tests for the terminal port of
// `src/vs/base/browser/ui/table/tableWidget.ts`. The upstream table has no
// test file of its own; these cases cover the portable contract: column
// constraints and header layout, cell renderer reuse/disposal, row selection,
// and option updates.

const std = @import("std");
const testing = std.testing;
const ui = @import("ui");
const event_mod = @import("../../../../common/event.zig");
const list = @import("../../../../browser/ui/list/list.zig");
const list_css = @import("../../../../browser/ui/list/media/list_css.zig");
const table_mod = @import("../../../../browser/ui/table/tableWidget.zig");

const Allocator = std.mem.Allocator;
const Table = table_mod.Table;
const TableColumn = table_mod.TableColumn;
const TableRenderer = table_mod.TableRenderer;

const Row = struct {
    name: u8,
    value: u8,
};

var project_context: u8 = 0;
var delegate_context: u8 = 0;

fn projectRow(_: *anyopaque, row: list.Element) list.Element {
    return row;
}

fn rowHeight(_: *anyopaque, _: list.Element) f64 {
    return 1;
}

const CellState = struct {
    template_id: usize,
    field: enum { name, value },
    template_calls: usize = 0,
    element_calls: usize = 0,
    dispose_element_calls: usize = 0,
    dispose_template_calls: usize = 0,
    last_details: ui.RowDetails = .{},

    fn renderTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const self: *CellState = @ptrCast(@alignCast(context));
        self.template_calls += 1;
        const text = try container.ownerDocument().createText(" ");
        return @ptrCast(try container.appendChild(text));
    }

    fn renderElement(
        context: *anyopaque,
        row_element: list.Element,
        _: usize,
        template: *anyopaque,
        details: ui.RowDetails,
    ) anyerror!void {
        const self: *CellState = @ptrCast(@alignCast(context));
        self.element_calls += 1;
        self.last_details = details;
        const row: *const Row = @ptrCast(@alignCast(row_element));
        const text: *ui.Node = @ptrCast(@alignCast(template));
        switch (self.field) {
            .name => try text.setTextContent(&[_]u8{row.name}),
            .value => try text.setTextContent(&[_]u8{row.value}),
        }
    }

    fn disposeElement(context: *anyopaque, _: list.Element, _: usize, _: *anyopaque) void {
        const self: *CellState = @ptrCast(@alignCast(context));
        self.dispose_element_calls += 1;
    }

    fn disposeTemplate(context: *anyopaque, _: *anyopaque) void {
        const self: *CellState = @ptrCast(@alignCast(context));
        self.dispose_template_calls += 1;
    }

    fn renderer(self: *CellState) TableRenderer {
        return .{
            .context = self,
            .template_id = self.template_id,
            .render_template = renderTemplate,
            .render_element = renderElement,
            .dispose_element = disposeElement,
            .dispose_template = disposeTemplate,
        };
    }
};

fn makeDelegate() table_mod.TableVirtualDelegate {
    return .{
        .context = @ptrCast(&delegate_context),
        .get_height = rowHeight,
        .header_row_height = 1,
    };
}

fn makeColumns() [2]TableColumn {
    return .{
        .{
            .label = "Name",
            .template_id = 1,
            .project_context = @ptrCast(&project_context),
            .project = projectRow,
            .weight = 1,
            .minimum_width = 3,
            .maximum_width = 20,
        },
        .{
            .label = "Value",
            .template_id = 2,
            .project_context = @ptrCast(&project_context),
            .project = projectRow,
            .weight = 2,
            .minimum_width = 1,
            .maximum_width = 30,
        },
    };
}

fn rowElements(rows: []Row, out: []list.Element) void {
    for (rows, out) |*row, *element| element.* = @ptrCast(row);
}

fn findCellRecursive(node: *ui.Node, column_index: []const u8) ?*ui.Node {
    var child = node.firstChild();
    while (child) |current| : (child = current.nextSibling()) {
        if (std.mem.eql(u8, current.getAttribute("data-col-index") orelse "", column_index)) return current;
        if (findCellRecursive(current, column_index)) |found| return found;
    }
    return null;
}

const WindowFixture = struct {
    window: ui.Window,
    root: *ui.Node,

    fn init(self: *WindowFixture, allocator: Allocator, cols: usize, rows: usize) !void {
        self.window = try ui.Window.init(allocator, .{ .cols = cols, .rows = rows });
        errdefer self.window.deinit();
        const doc = self.window.document();
        self.root = try doc.createElement(.div);
        try self.root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(cols) },
            .height = .{ .cells = @floatFromInt(rows) },
        });
        doc.setRoot(self.root);
    }

    fn deinit(self: *WindowFixture) void {
        self.window.deinit();
    }

    fn paint(self: *WindowFixture, table: *Table, rect: ui.Rect) !void {
        try table.renderDom(self.window.document(), self.root, rect, null);
        try self.window.paintFrame();
    }
};

test "Table: missing column template renderer is reported" {
    const allocator = testing.allocator;
    var name_state = CellState{ .template_id = 1, .field = .name };
    const renderers = [_]TableRenderer{name_state.renderer()};
    var columns = makeColumns();

    try testing.expectError(error.MissingTableRenderer, Table.init(
        allocator,
        makeDelegate(),
        &columns,
        &renderers,
    ));
}

test "Table: column weights, min/max constraints and header layout" {
    const allocator = testing.allocator;
    var name_state = CellState{ .template_id = 1, .field = .name };
    var value_state = CellState{ .template_id = 2, .field = .value };
    const renderers = [_]TableRenderer{ name_state.renderer(), value_state.renderer() };
    var columns = makeColumns();
    var table = try Table.init(allocator, makeDelegate(), &columns, &renderers);

    try testing.expectEqualStrings("Name", table.getColumnLabels()[0]);
    try testing.expectEqualStrings("Value", table.getColumnLabels()[1]);
    try testing.expectEqual(@as(usize, 2), table.columnCount());
    try table.layout(5, 30);
    try testing.expectEqual(@as(?usize, 10), table.columnWidth(0));
    try testing.expectEqual(@as(?usize, 20), table.columnWidth(1));
    try testing.expectEqual(@as(?usize, 0), table.columnOffset(0));
    try testing.expectEqual(@as(?usize, 10), table.columnOffset(1));

    try table.resizeColumn(0, 50);
    try testing.expectEqual(@as(?usize, 15), table.columnWidth(0));
    try testing.expectEqual(@as(?usize, 15), table.columnWidth(1));
    try testing.expectEqual(@as(?usize, 15), table.columnOffset(1));

    // The maximum width is enforced through SplitView's view bounds.
    try table.resizeColumn(0, 90);
    try testing.expectEqual(@as(?usize, 20), table.columnWidth(0));
    try testing.expectEqual(@as(?usize, 10), table.columnWidth(1));

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 30, 6);
    defer fixture.deinit();
    defer table.deinit();
    try fixture.paint(table, ui.Rect.fromFloats(0, 0, 30, 6));

    const name_header = table.headerElement(0).?;
    const value_header = table.headerElement(1).?;
    const name_text = try name_header.textContentAlloc(allocator);
    defer allocator.free(name_text);
    const value_text = try value_header.textContentAlloc(allocator);
    defer allocator.free(value_text);
    try testing.expectEqualStrings("Name", name_text);
    try testing.expectEqualStrings("Value", value_text);
    try testing.expectEqual(@as(?usize, 20), table.columnWidth(0));
    try testing.expectEqual(@as(?usize, 10), table.columnWidth(1));
    try testing.expectEqual(@as(f32, 20), name_header.style().width.?.cells);
}

test "Table: width constraint changes relayout columns and cells" {
    const allocator = testing.allocator;
    var name_state = CellState{ .template_id = 1, .field = .name };
    var value_state = CellState{ .template_id = 2, .field = .value };
    var constraints = event_mod.Emitter(void).init(allocator);
    defer constraints.deinit();
    const renderers = [_]TableRenderer{ name_state.renderer(), value_state.renderer() };
    var columns = makeColumns();
    columns[0].on_did_change_width_constraints = &constraints;
    var table = try Table.init(allocator, makeDelegate(), &columns, &renderers);
    defer table.deinit();

    try table.layout(5, 30);
    try testing.expectEqual(@as(?usize, 10), table.columnWidth(0));
    try testing.expectEqual(@as(?usize, 20), table.columnWidth(1));

    table.columns[0].maximum_width = 5;
    try constraints.fire({});
    try testing.expectEqual(@as(?usize, 5), table.columnWidth(0));
    try testing.expectEqual(@as(?usize, 25), table.columnWidth(1));
}

test "Table: rows reuse list renderer templates and dispose per column" {
    const allocator = testing.allocator;
    var name_state = CellState{ .template_id = 1, .field = .name };
    var value_state = CellState{ .template_id = 2, .field = .value };
    const renderers = [_]TableRenderer{ name_state.renderer(), value_state.renderer() };
    var columns = makeColumns();
    var table = try Table.init(allocator, makeDelegate(), &columns, &renderers);

    var rows = [_]Row{
        .{ .name = 'a', .value = '1' },
        .{ .name = 'b', .value = '2' },
        .{ .name = 'c', .value = '3' },
    };
    var elements: [rows.len]list.Element = undefined;
    rowElements(&rows, &elements);
    try table.splice(0, 0, &elements);
    try testing.expectEqual(@as(usize, 3), table.length());
    try testing.expectEqual(@as(?usize, 1), table.indexOf(@ptrCast(&rows[1])));
    try testing.expectEqual(@as(?*const anyopaque, @ptrCast(&rows[1])), table.row(1));

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 30, 6);
    defer fixture.deinit();
    defer table.deinit();
    try fixture.paint(table, ui.Rect.fromFloats(0, 0, 30, 6));

    try testing.expectEqual(@as(usize, 3), name_state.template_calls);
    try testing.expectEqual(@as(usize, 3), value_state.template_calls);
    try testing.expectEqual(@as(usize, 3), name_state.element_calls);
    try testing.expectEqual(@as(usize, 3), value_state.element_calls);

    const row_node = table.list.view.domElement(0).?;
    const name_cell = findCellRecursive(row_node, "0").?;
    const value_cell = findCellRecursive(row_node, "1").?;
    const name_text = try name_cell.textContentAlloc(allocator);
    defer allocator.free(name_text);
    const value_text = try value_cell.textContentAlloc(allocator);
    defer allocator.free(value_text);
    try testing.expectEqualStrings("a", name_text);
    try testing.expectEqualStrings("1", value_text);

    try table.resizeColumn(0, 70);
    try testing.expectEqual(@as(usize, 3), name_state.template_calls);
    try testing.expectEqual(@as(f32, 20), name_cell.style().width.?.cells);

    // Replacing rows in place keeps templates and renders the new cells.
    var replacement = [_]Row{
        .{ .name = 'x', .value = '7' },
        .{ .name = 'y', .value = '8' },
        .{ .name = 'z', .value = '9' },
    };
    var replacement_elements: [replacement.len]list.Element = undefined;
    rowElements(&replacement, &replacement_elements);
    try table.splice(0, 3, &replacement_elements);
    try fixture.paint(table, ui.Rect.fromFloats(0, 0, 30, 6));
    try testing.expectEqual(@as(usize, 3), name_state.template_calls);
    try testing.expectEqual(@as(usize, 6), name_state.element_calls);

    // A row leaving the render window is disposed through each cell renderer.
    try fixture.paint(table, ui.Rect.fromFloats(0, 0, 30, 2));
    try testing.expect(name_state.dispose_element_calls > 0);
    try testing.expectEqual(name_state.dispose_element_calls, value_state.dispose_element_calls);
}

test "Table: selection arrays, selected elements and rendered selected rows" {
    const allocator = testing.allocator;
    var name_state = CellState{ .template_id = 1, .field = .name };
    var value_state = CellState{ .template_id = 2, .field = .value };
    const renderers = [_]TableRenderer{ name_state.renderer(), value_state.renderer() };
    var columns = makeColumns();
    var table = try Table.init(allocator, makeDelegate(), &columns, &renderers);

    var rows = [_]Row{
        .{ .name = 'a', .value = '1' },
        .{ .name = 'b', .value = '2' },
        .{ .name = 'c', .value = '3' },
    };
    var elements: [rows.len]list.Element = undefined;
    rowElements(&rows, &elements);
    try table.splice(0, 0, &elements);

    table.setSelection(&.{ 0, 2 });
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, table.getSelection());
    const selected = try table.getSelectedElements();
    defer allocator.free(selected);
    try testing.expectEqual(elements[0], selected[0]);
    try testing.expectEqual(elements[2], selected[1]);

    table.setAnchor(2);
    try testing.expectEqual(@as(?usize, 2), table.getAnchor());

    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 30, 6);
    defer fixture.deinit();
    defer table.deinit();
    try fixture.paint(table, ui.Rect.fromFloats(0, 0, 30, 6));
    try testing.expect(table.list.view.domElement(0).?.hasClass(@backingInt(list_css.Class.selected)));
    try testing.expect(!table.list.view.domElement(1).?.hasClass(@backingInt(list_css.Class.selected)));
    try testing.expect(table.list.view.domElement(2).?.hasClass(@backingInt(list_css.Class.selected)));
    try testing.expect(name_state.last_details.selected);

    table.setDomFocus(true);
    var home = ui.KeyEvent{ .key = .home };
    try testing.expect(table.handleKey(&home));
    try testing.expectEqualSlices(usize, &.{0}, table.getSelection());
}

test "Table: updateOptions forwards list width/padding and multi-selection options" {
    const allocator = testing.allocator;
    var name_state = CellState{ .template_id = 1, .field = .name };
    var value_state = CellState{ .template_id = 2, .field = .value };
    const renderers = [_]TableRenderer{ name_state.renderer(), value_state.renderer() };
    var columns = makeColumns();
    var table = try Table.init(allocator, makeDelegate(), &columns, &renderers);

    var rows = [_]Row{
        .{ .name = 'a', .value = '1' },
        .{ .name = 'b', .value = '2' },
        .{ .name = 'c', .value = '3' },
    };
    var elements: [rows.len]list.Element = undefined;
    rowElements(&rows, &elements);
    try table.splice(0, 0, &elements);
    try table.layout(6, 30);
    table.setSelection(&.{0});
    table.setAnchor(0);

    try table.updateOptions(.{
        .padding_bottom = 1.5,
        .horizontal_scrolling = true,
        .multiple_selection_support = false,
        .scroll_by_page = true,
        .smooth_scrolling = true,
        .mouse_wheel_scroll_sensitivity = 2.5,
        .fast_scroll_sensitivity = 4,
    });
    try testing.expectEqual(@as(f64, 1.5), table.list.view.padding_bottom);
    try testing.expect(table.list.view.horizontal_scrolling);
    try testing.expect(!table.list.multiple_selection_support);
    try testing.expect(table.list.view.scroll_by_page);
    try testing.expect(table.list.view.smooth_scrolling);
    try testing.expectEqual(@as(f64, 2.5), table.list.view.mouse_wheel_scroll_sensitivity);
    try testing.expectEqual(@as(f64, 4), table.list.view.fast_scroll_sensitivity);

    // Shift-click no longer extends the range when multiple selection is off.
    var fixture: WindowFixture = undefined;
    try fixture.init(allocator, 30, 8);
    defer fixture.deinit();
    defer table.deinit();
    try fixture.paint(table, ui.Rect.fromFloats(0, 0, 30, 8));
    var click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 2, .button = .left, .mods = .{ .shift = true } };
    try testing.expect(table.handleMouse(&click));
    try testing.expectEqualSlices(usize, &.{1}, table.getSelection());

    try table.updateOptions(.{ .padding_bottom = 0, .horizontal_scrolling = false });
    try testing.expectEqual(@as(f64, 0), table.list.view.padding_bottom);
    try testing.expect(!table.list.view.horizontal_scrolling);
}
