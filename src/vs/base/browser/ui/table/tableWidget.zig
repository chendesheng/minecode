// Port of `src/vs/base/browser/ui/table/tableWidget.ts`.
//
// The portable slice keeps upstream composition: `Table` owns a horizontal
// `SplitView` whose views are `ColumnHeader`s, a `ListWidget` for rows, and a
// `TableListRenderer` implementing the same `IListRenderer` contract as a list
// row. Cell renderers are `TableRenderer` values (the Zig `DomRenderer`),
// selected by column `template_id` and disposed with the row template.
//
// Terminal adaptations:
// - widths/weights and `headerRowHeight` are whole cells; the browser pixel
//   minimum width default of 120 is kept numerically in cells;
// - `renderDom` replaces the DOM container/list layout pair. It creates the
//   `.monaco-table-tr` flex row and absolute header cells, while the existing
//   `ListView` row host pools/disposes row templates;
// - hover tooltips, split-view sash reset gestures, custom list styling and
//   the browser event payloads (`browserEvent`/touch/context-menu) are not
//   part of this terminal slice;
// - the current `ListWidget` has selection arrays but no separate focus array,
//   so selection APIs are ported and focus-array APIs are intentionally absent.

const std = @import("std");
const ui = @import("ui");
const list = @import("../list/list.zig");
const list_widget_mod = @import("../list/listWidget.zig");
const splitview = @import("../splitview/splitview.zig");
const table_mod = @import("./table.zig");

const Allocator = std.mem.Allocator;

pub const Element = list.Element;
pub const TableColumn = table_mod.TableColumn;
pub const TableRenderer = table_mod.TableRenderer;
pub const TableVirtualDelegate = table_mod.TableVirtualDelegate;
pub const TableEvent = table_mod.TableEvent;
pub const TableContextMenuEvent = table_mod.TableContextMenuEvent;

const Split = splitview.SplitView(void);
const ChangeEmitter = splitview.ChangeEmitter;

/// Upstream `ColumnHeader.minimumSize` falls back to `120` pixels.
const default_column_minimum_width: usize = 120;

/// `TableListRenderer.TemplateId` / the list row delegate's template id.
pub const table_list_renderer_template_id: usize = 0;

pub const Options = struct {
    /// Upstream `IListOptions.horizontalScrolling` is optional: null leaves
    /// the choice to the workbench configuration; the base table itself
    /// treats null as false.
    horizontal_scrolling: ?bool = null,
    support_dynamic_heights: bool = false,
    padding_bottom: f64 = 0,
    user_selection: bool = false,
    multiple_selection_support: bool = true,
    scroll_by_page: bool = false,
    smooth_scrolling: bool = false,
    mouse_wheel_scroll_sensitivity: f64 = 1,
    fast_scroll_sensitivity: f64 = 5,
};

pub const OptionsUpdate = struct {
    padding_bottom: ?f64 = null,
    horizontal_scrolling: ?bool = null,
    multiple_selection_support: ?bool = null,
    scroll_by_page: ?bool = null,
    smooth_scrolling: ?bool = null,
    mouse_wheel_scroll_sensitivity: ?f64 = null,
    fast_scroll_sensitivity: ?f64 = null,
};

const RowDelegateAdapter = struct {
    delegate: TableVirtualDelegate,

    fn interface(self: *RowDelegateAdapter) list.VirtualDelegate {
        return .{
            .context = self,
            .get_height = getHeight,
            .get_template_id = getTemplateId,
        };
    }

    fn getHeight(context: *anyopaque, element: Element) f64 {
        const self: *RowDelegateAdapter = @ptrCast(@alignCast(context));
        return self.delegate.height(element);
    }

    fn getTemplateId(_: *anyopaque, _: Element) usize {
        return table_list_renderer_template_id;
    }
};

/// Port of `ColumnHeader<TRow, TCell>`. The terminal view keeps the label in
/// a header cell node created by `Table.renderDom`; the column header itself
/// is the `SplitView` view that publishes width constraint changes.
pub const ColumnHeader = struct {
    allocator: Allocator,
    table: *Table,
    column: *TableColumn,
    index: usize,
    change: ChangeEmitter,
    constraint_listener: ?usize = null,

    pub fn create(table: *Table, index: usize) !*ColumnHeader {
        const allocator = table.allocator;
        const header = try allocator.create(ColumnHeader);
        errdefer allocator.destroy(header);
        header.* = .{
            .allocator = allocator,
            .table = table,
            .column = &table.columns[index],
            .index = index,
            .change = ChangeEmitter.init(allocator),
        };
        errdefer header.change.deinit();
        if (header.column.on_did_change_width_constraints) |emitter| {
            header.constraint_listener = try emitter.listen(header, onConstraintsChanged);
        }
        return header;
    }

    pub fn deinit(self: *ColumnHeader) void {
        if (self.constraint_listener) |listener| {
            if (self.column.on_did_change_width_constraints) |emitter| emitter.unlisten(listener);
        }
        self.change.deinit();
        self.allocator.destroy(self);
    }

    pub fn minimumSize(self: *const ColumnHeader) usize {
        return self.column.minimum_width orelse default_column_minimum_width;
    }

    pub fn maximumSize(self: *const ColumnHeader) usize {
        return self.column.maximum_width orelse std.math.maxInt(usize);
    }

    /// Port of `IView.onDidChange` for this column. Constraint changes are
    /// bridged to the SplitView's preferred-size emitter; `null` keeps the
    /// current size and re-clamps against the new bounds.
    fn onConstraintsChanged(_: void, header: *ColumnHeader) anyerror!void {
        try header.change.fire(null);
    }

    fn minimumSizeCallback(context: *anyopaque) usize {
        const self: *ColumnHeader = @ptrCast(@alignCast(context));
        return self.minimumSize();
    }

    fn maximumSizeCallback(context: *anyopaque) usize {
        const self: *ColumnHeader = @ptrCast(@alignCast(context));
        return self.maximumSize();
    }

    fn changeCallback(context: *anyopaque) *ChangeEmitter {
        const self: *ColumnHeader = @ptrCast(@alignCast(context));
        return &self.change;
    }

    fn layoutCallback(context: *anyopaque, size: usize, offset: usize, layout_context: ?void) void {
        _ = offset;
        _ = layout_context;
        const self: *ColumnHeader = @ptrCast(@alignCast(context));
        if (self.table.renderer) |renderer| renderer.layoutColumn(self.index, size);
    }

    pub fn interface(self: *ColumnHeader) splitview.IView(void) {
        return .{
            .context = self,
            .get_minimum_size = minimumSizeCallback,
            .get_maximum_size = maximumSizeCallback,
            .get_on_did_change = changeCallback,
            .layout_fn = layoutCallback,
        };
    }
};

const CellTemplate = struct {
    container: *ui.Node,
    template: *anyopaque,
};

const RowTemplateData = struct {
    container: *ui.Node,
    row: *ui.Node,
    cells: []CellTemplate,
};

/// Port of `TableListRenderer<TRow>`: an `IListRenderer` whose template owns
/// one cell container/template per column.
pub const TableListRenderer = struct {
    allocator: Allocator,
    table: *Table,
    rendered_templates: std.ArrayList(*RowTemplateData),

    pub fn init(allocator: Allocator, table: *Table) TableListRenderer {
        return .{
            .allocator = allocator,
            .table = table,
            .rendered_templates = .empty,
        };
    }

    pub fn deinit(self: *TableListRenderer) void {
        self.rendered_templates.deinit(self.allocator);
    }

    pub fn domRenderer(self: *TableListRenderer) list.DomRenderer {
        return .{
            .context = self,
            .template_id = table_list_renderer_template_id,
            .render_template = renderTemplateCallback,
            .render_element = renderElementCallback,
            .dispose_element = disposeElementCallback,
            .dispose_template = disposeTemplateCallback,
        };
    }

    fn columnSize(self: *const TableListRenderer, index: usize) usize {
        return self.table.splitview.getViewSize(index) orelse 0;
    }

    fn renderTemplateCallback(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const self: *TableListRenderer = @ptrCast(@alignCast(context));
        return @ptrCast(try self.renderTemplate(container));
    }

    fn renderTemplate(self: *TableListRenderer, container: *ui.Node) !*RowTemplateData {
        const doc = container.ownerDocument();
        const row = try doc.createElement(.div);
        try row.setStyle(rowContainerStyle());
        _ = try container.appendChild(row);
        errdefer container.clearChildren();

        const cells = try self.allocator.alloc(CellTemplate, self.table.columns.len);
        errdefer self.allocator.free(cells);
        var created: usize = 0;
        errdefer {
            for (0..created) |index| {
                const renderer = self.table.cell_renderers[index];
                if (renderer.dispose_template) |dispose| dispose(renderer.context, cells[index].template);
            }
        }

        for (self.table.columns, 0..) |*column, index| {
            _ = column;
            const cell_node = try doc.createElement(.div);
            var attribute_buffer: [32]u8 = undefined;
            const column_index = try std.fmt.bufPrint(&attribute_buffer, "{d}", .{index});
            try cell_node.setAttribute("data-col-index", column_index);
            try cell_node.setStyle(cellStyle(self.columnSize(index)));
            _ = try row.appendChild(cell_node);

            const renderer = self.table.cell_renderers[index];
            const template = try renderer.render_template(renderer.context, cell_node);
            cells[index] = .{ .container = cell_node, .template = template };
            created = index + 1;
        }

        const data = try self.allocator.create(RowTemplateData);
        errdefer self.allocator.destroy(data);
        data.* = .{ .container = container, .row = row, .cells = cells };
        try self.rendered_templates.append(self.allocator, data);
        return data;
    }

    fn renderElementCallback(
        context: *anyopaque,
        element: Element,
        index: usize,
        template: *anyopaque,
        details: list.DomRowDetails,
    ) anyerror!void {
        const self: *TableListRenderer = @ptrCast(@alignCast(context));
        const data: *RowTemplateData = @ptrCast(@alignCast(template));
        for (self.table.columns, 0..) |*column, cell_index| {
            const renderer = self.table.cell_renderers[cell_index];
            try renderer.render_element(
                renderer.context,
                column.projectCell(element),
                index,
                data.cells[cell_index].template,
                details,
            );
        }
    }

    fn disposeElementCallback(
        context: *anyopaque,
        element: Element,
        index: usize,
        template: *anyopaque,
    ) void {
        const self: *TableListRenderer = @ptrCast(@alignCast(context));
        const data: *RowTemplateData = @ptrCast(@alignCast(template));
        for (self.table.columns, 0..) |*column, cell_index| {
            const renderer = self.table.cell_renderers[cell_index];
            if (renderer.dispose_element) |dispose| {
                dispose(
                    renderer.context,
                    column.projectCell(element),
                    index,
                    data.cells[cell_index].template,
                );
            }
        }
    }

    fn disposeTemplateCallback(context: *anyopaque, template: *anyopaque) void {
        const self: *TableListRenderer = @ptrCast(@alignCast(context));
        const data: *RowTemplateData = @ptrCast(@alignCast(template));
        for (self.table.cell_renderers, 0..) |renderer, index| {
            if (renderer.dispose_template) |dispose| dispose(renderer.context, data.cells[index].template);
        }
        data.container.clearChildren();
        for (self.rendered_templates.items, 0..) |entry, index| {
            if (entry == data) {
                _ = self.rendered_templates.orderedRemove(index);
                break;
            }
        }
        self.allocator.free(data.cells);
        self.allocator.destroy(data);
    }

    /// Port of `TableListRenderer.layoutColumn`: update live cell containers
    /// without re-rendering their templates.
    pub fn layoutColumn(self: *TableListRenderer, index: usize, size: usize) void {
        if (index >= self.table.columns.len) return;
        for (self.rendered_templates.items) |data| {
            if (index >= data.cells.len) continue;
            var style = data.cells[index].container.style();
            style.width = .{ .cells = @floatFromInt(size) };
            if (!std.meta.eql(style, data.cells[index].container.style())) {
                data.cells[index].container.setStyle(style) catch {};
            }
        }
    }

    pub fn renderedTemplateCount(self: *const TableListRenderer) usize {
        return self.rendered_templates.items.len;
    }
};

fn rowContainerStyle() ui.Style {
    return .{
        .display = .flex,
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .white_space = .nowrap,
        .overflow = .hidden,
    };
}

fn cellStyle(width: usize) ui.Style {
    return .{
        .flex_shrink = 0,
        .width = .{ .cells = @floatFromInt(width) },
        .overflow = .hidden,
        .white_space = .nowrap,
        .text_overflow = .ellipsis,
    };
}

fn applyStyle(node: *ui.Node, style: ui.Style) !void {
    if (!std.meta.eql(style, node.style())) try node.setStyle(style);
}

/// Port of `Table<TRow>`. Heap allocation is deliberate: column header views
/// and the list delegate carry callbacks whose context is the table itself.
pub const Table = struct {
    allocator: Allocator,
    delegate: TableVirtualDelegate,
    row_delegate: RowDelegateAdapter = undefined,
    columns: []TableColumn = &.{},
    labels: [][]const u8 = &.{},
    cell_renderers: []list.DomRenderer = &.{},
    headers: []*ColumnHeader = &.{},
    headers_initialized: usize = 0,
    header_cells: []?*ui.Node = &.{},
    splitview: Split = undefined,
    renderer: ?*TableListRenderer = null,
    list: list_widget_mod.ListWidget = undefined,
    list_initialized: bool = false,
    cached_width: usize = 0,
    cached_height: usize = 0,
    laid_out: bool = false,
    dom_node: ?*ui.Node = null,
    header_node: ?*ui.Node = null,
    doc: ?*ui.Document = null,
    parent: ?*ui.Node = null,

    pub fn init(
        allocator: Allocator,
        delegate: TableVirtualDelegate,
        columns: []const TableColumn,
        renderers: []const TableRenderer,
    ) !*Table {
        return initWithOptions(allocator, delegate, columns, renderers, .{});
    }

    pub fn initWithOptions(
        allocator: Allocator,
        delegate: TableVirtualDelegate,
        columns: []const TableColumn,
        renderers: []const TableRenderer,
        options: Options,
    ) !*Table {
        const self = try allocator.create(Table);
        self.* = .{
            .allocator = allocator,
            .delegate = delegate,
            .row_delegate = .{ .delegate = delegate },
            .splitview = Split.init(allocator),
        };
        errdefer self.deinit();

        self.columns = try allocator.dupe(TableColumn, columns);
        self.labels = try allocator.alloc([]const u8, columns.len);
        for (self.columns, 0..) |column, index| self.labels[index] = column.label;

        self.cell_renderers = try allocator.alloc(list.DomRenderer, columns.len);
        for (self.columns, 0..) |column, index| {
            var found: ?list.DomRenderer = null;
            for (renderers) |renderer| {
                if (renderer.template_id == column.template_id) found = renderer;
            }
            self.cell_renderers[index] = found orelse return error.MissingTableRenderer;
        }

        self.header_cells = try allocator.alloc(?*ui.Node, columns.len);
        @memset(self.header_cells, null);

        const renderer = try allocator.create(TableListRenderer);
        renderer.* = TableListRenderer.init(allocator, self);
        self.renderer = renderer;

        self.headers = try allocator.alloc(*ColumnHeader, columns.len);
        for (0..columns.len) |index| {
            self.headers[index] = try ColumnHeader.create(self, index);
            self.headers_initialized = index + 1;
        }

        var total_weight: usize = 0;
        for (self.headers) |header| {
            total_weight +|= header.column.weight;
            try self.splitview.addView(
                header.interface(),
                .{ .fixed = header.column.weight },
                null,
                true,
            );
        }

        // Upstream passes a descriptor whose size and view sizes are the
        // column weights. `SplitView.addView` can skip the initial layout, so
        // seed the same content size and proportions here before the first
        // real layout in `Table.layout`.
        self.splitview.state.size = total_weight;
        self.splitview.state.content_size = total_weight;
        if (total_weight > 0) {
            var proportions: std.ArrayList(?f64) = .empty;
            errdefer proportions.deinit(allocator);
            try proportions.ensureTotalCapacity(allocator, self.columns.len);
            for (self.splitview.state.view_items.items) |item| {
                const proportion: ?f64 = if (item.proportional_layout and item.visible())
                    @as(f64, @floatFromInt(item.size)) / @as(f64, @floatFromInt(total_weight))
                else
                    null;
                proportions.appendAssumeCapacity(proportion);
            }
            self.splitview.state.proportions = proportions;
        }

        self.list = try list_widget_mod.ListWidget.initWithOptions(
            allocator,
            self.row_delegate.interface(),
            .{
                .horizontal_scrolling = options.horizontal_scrolling orelse false,
                .support_dynamic_heights = options.support_dynamic_heights,
                .padding_bottom = options.padding_bottom,
                .user_selection = options.user_selection,
                .scroll_by_page = options.scroll_by_page,
                .smooth_scrolling = options.smooth_scrolling,
                .mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
                .fast_scroll_sensitivity = options.fast_scroll_sensitivity,
            },
        );
        self.list_initialized = true;
        self.list.multiple_selection_support = options.multiple_selection_support;
        self.list.view.setDomRenderer(self.renderer.?.domRenderer());
        return self;
    }

    pub fn deinit(self: *Table) void {
        self.deinitContents();
        self.allocator.destroy(self);
    }

    fn deinitContents(self: *Table) void {
        if (self.list_initialized) {
            self.list.deinit();
            self.list_initialized = false;
        }
        if (self.dom_node) |root| root.remove();
        self.dom_node = null;
        self.header_node = null;
        self.splitview.deinit();
        for (self.headers[0..self.headers_initialized]) |header| header.deinit();
        if (self.headers.len > 0) self.allocator.free(self.headers);
        self.headers = &.{};
        self.headers_initialized = 0;
        if (self.renderer) |renderer| {
            renderer.deinit();
            self.allocator.destroy(renderer);
            self.renderer = null;
        }
        if (self.header_cells.len > 0) self.allocator.free(self.header_cells);
        self.header_cells = &.{};
        if (self.cell_renderers.len > 0) self.allocator.free(self.cell_renderers);
        self.cell_renderers = &.{};
        if (self.labels.len > 0) self.allocator.free(self.labels);
        self.labels = &.{};
        if (self.columns.len > 0) self.allocator.free(self.columns);
        self.columns = &.{};
    }

    pub fn getColumnLabels(self: *const Table) []const []const u8 {
        return self.labels;
    }

    pub fn columnCount(self: *const Table) usize {
        return self.columns.len;
    }

    pub fn columnWidth(self: *const Table, index: usize) ?usize {
        return self.splitview.getViewSize(index);
    }

    pub fn columnOffset(self: *const Table, index: usize) ?usize {
        return self.splitview.getViewOffset(index);
    }

    /// Port of `Table.resizeColumn(index, percentage)`. The percentage is of
    /// the last cached table width; the resulting cell count is rounded.
    pub fn resizeColumn(self: *Table, index: usize, percentage: f64) !void {
        if (index >= self.columns.len) return;
        const size = @round((percentage / 100.0) * @as(f64, @floatFromInt(self.cached_width)));
        if (size > 0) {
            try self.splitview.resizeView(index, @intFromFloat(size));
        } else {
            try self.splitview.resizeView(index, 0);
        }
        try self.syncHeaderGeometry();
    }

    pub fn updateOptions(self: *Table, options: OptionsUpdate) !void {
        try self.list.updateOptions(.{
            .padding_bottom = options.padding_bottom,
            .horizontal_scrolling = options.horizontal_scrolling,
            .scroll_by_page = options.scroll_by_page,
            .smooth_scrolling = options.smooth_scrolling,
            .mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
            .fast_scroll_sensitivity = options.fast_scroll_sensitivity,
        });
        if (options.multiple_selection_support) |value| {
            self.list.multiple_selection_support = value;
        }
    }

    pub fn splice(self: *Table, start: usize, delete_count: usize, elements: []const Element) !void {
        try self.list.splice(start, delete_count, elements);
    }

    pub fn rerender(self: *Table) !void {
        try self.list.rerender();
    }

    pub fn row(self: *const Table, index: usize) ?Element {
        return self.list.view.elementAt(index);
    }

    pub fn indexOf(self: *const Table, element: Element) ?usize {
        for (self.list.view.items.items, 0..) |item, index| {
            if (item.element == element) return index;
        }
        return null;
    }

    pub fn length(self: *const Table) usize {
        return self.list.count();
    }

    pub fn getHTMLElement(self: *const Table) ?*ui.Node {
        return self.dom_node;
    }

    pub fn headerElement(self: *const Table, index: usize) ?*ui.Node {
        if (index >= self.header_cells.len) return null;
        return self.header_cells[index];
    }

    pub fn getSelection(self: *const Table) []const usize {
        return self.list.getSelection();
    }

    pub fn setSelection(self: *Table, indexes: []const usize) void {
        self.list.setSelectionArray(indexes);
    }

    /// Returns the selected rows in selection order. The returned slice is
    /// owned by the caller and must be freed with the table's allocator.
    pub fn getSelectedElements(self: *const Table) ![]Element {
        const selection = self.list.getSelection();
        const elements = try self.allocator.alloc(Element, selection.len);
        errdefer self.allocator.free(elements);
        for (selection, 0..) |index, position| {
            elements[position] = self.row(index) orelse return error.InvalidTableSelectionIndex;
        }
        return elements;
    }

    pub fn getFocus(self: *const Table) []const usize {
        return self.list.getFocus();
    }

    pub fn setFocus(self: *Table, indexes: []const usize) void {
        self.list.setFocusIndices(indexes);
    }

    /// Returns the focused rows in focus order. Caller owns the slice.
    pub fn getFocusedElements(self: *const Table) ![]Element {
        const focus = self.list.getFocus();
        const elements = try self.allocator.alloc(Element, focus.len);
        errdefer self.allocator.free(elements);
        for (focus, 0..) |index, position| {
            elements[position] = self.row(index) orelse return error.InvalidTableFocusIndex;
        }
        return elements;
    }

    /// Focuses (but does not select) the first row.
    pub fn focusFirst(self: *Table) void {
        if (self.length() == 0) return;
        self.list.setFocusIndices(&.{0});
        self.list.view.revealAt(0, 0);
    }

    pub fn focusLast(self: *Table) void {
        if (self.length() == 0) return;
        const index = self.length() - 1;
        self.list.setFocusIndices(&.{index});
        self.list.view.revealAt(index, 0);
    }

    pub fn focusNext(self: *Table, count: usize, loop: bool) void {
        const row_count = self.length();
        if (row_count == 0) return;
        const current = if (self.list.getFocus().len > 0) self.list.getFocus()[0] else 0;
        var next = current +| count;
        if (next >= row_count) next = if (loop) next % row_count else row_count - 1;
        self.list.setFocusIndices(&.{next});
        self.list.view.revealAt(next, 0);
    }

    pub fn focusPrevious(self: *Table, count: usize, loop: bool) void {
        const row_count = self.length();
        if (row_count == 0) return;
        const current = if (self.list.getFocus().len > 0) self.list.getFocus()[0] else 0;
        var next = current -| count;
        if (count > current and loop) {
            const remainder = (count - current) % row_count;
            next = if (remainder == 0) 0 else row_count - remainder;
        }
        self.list.setFocusIndices(&.{next});
        self.list.view.revealAt(next, 0);
    }

    /// Port of `List.getRelativeTop`: null when the row is outside the
    /// viewport, otherwise its 0..1 fractional position within the view.
    pub fn getRelativeTop(self: *const Table, index: usize) ?f64 {
        if (index >= self.length()) return null;
        const view = &self.list.view;
        const top = view.range_map.positionAt(@intCast(index));
        const height = view.elementHeight(index);
        if (top < view.scroll_top or top + height > view.scroll_top + view.viewport_height) return null;
        const denominator = height - view.viewport_height;
        if (denominator == 0) return 0;
        return @abs((view.scroll_top - top) / denominator);
    }

    pub fn reveal(self: *Table, index: usize, relative_top: ?f64) void {
        if (index >= self.length()) return;
        if (relative_top) |relative| {
            const top = self.list.view.range_map.positionAt(@intCast(index));
            self.list.view.setScrollTop(top - relative);
        } else {
            self.list.view.revealAt(index, 0);
        }
    }

    pub fn setAnchor(self: *Table, index: ?usize) void {
        self.list.anchor = index;
    }

    pub fn getAnchor(self: *const Table) ?usize {
        return self.list.anchor;
    }

    pub fn domFocus(self: *Table) void {
        self.list.setFocus(true);
    }

    pub fn setDomFocus(self: *Table, focused: bool) void {
        self.list.setFocus(focused);
    }

    pub fn handleKey(self: *Table, event: *const ui.KeyEvent) bool {
        return self.list.handleKey(event);
    }

    pub fn handleMouse(self: *Table, event: *const ui.MouseEvent) bool {
        return self.list.handleMouse(event);
    }

    pub fn scrollTop(self: *const Table) f64 {
        return self.list.view.scroll_top;
    }

    pub fn setScrollTop(self: *Table, value: f64) void {
        self.list.view.setScrollTop(value);
    }

    pub fn setScrollbarColors(self: *Table, track_color: ?ui.Color, thumb_color: ui.Color) void {
        self.list.view.setScrollbarColors(track_color, thumb_color);
    }

    pub fn setScrollbarStyle(self: *Table, track_color: ?ui.Color, thumb_color: ui.Color, hover_color: ?ui.Color, active_color: ?ui.Color) void {
        self.list.view.setScrollbarStyle(track_color, thumb_color, hover_color, active_color);
    }

    pub fn scrollLeft(self: *const Table) usize {
        return self.list.scrollLeft();
    }

    pub fn setScrollLeft(self: *Table, value: usize) void {
        self.list.setScrollLeft(value);
    }

    pub fn scrollHeight(self: *const Table) f64 {
        return self.list.view.scrollHeight();
    }

    pub fn renderHeight(self: *const Table) f64 {
        return self.list.view.viewport_height;
    }

    /// Port of `Table.layout(height, width)`. Terminal callers place the
    /// header/list nodes through `renderDom`; this records and applies the
    /// proportions immediately, mirroring SplitView/list geometry changes.
    pub fn layout(self: *Table, height: ?usize, width: ?usize) !void {
        const actual_height = height orelse self.cached_height;
        const actual_width = width orelse self.cached_width;
        self.cached_height = actual_height;
        self.cached_width = actual_width;
        self.laid_out = true;

        try self.splitview.layout(actual_width, null);
        const list_height = actual_height -| self.delegate.header_row_height;
        if (self.list_initialized) {
            self.list.view.setViewportHeight(@floatFromInt(list_height));
        }
        try self.syncHeaderGeometry();
    }

    fn syncHeaderGeometry(self: *Table) !void {
        const header = self.header_node orelse return;
        var header_style = header.style();
        header_style.position = .absolute;
        header_style.left = .{ .cells = 0 };
        header_style.top = .{ .cells = 0 };
        header_style.width = .{ .cells = @floatFromInt(self.cached_width) };
        header_style.height = .{ .cells = @floatFromInt(self.delegate.header_row_height) };
        header_style.white_space = .nowrap;
        header_style.overflow = .hidden;
        try applyStyle(header, header_style);

        for (self.header_cells, 0..) |maybe_cell, index| {
            const cell = maybe_cell orelse continue;
            const size = self.splitview.getViewSize(index) orelse 0;
            const offset = self.splitview.getViewOffset(index) orelse 0;
            var style = cell.style();
            style.position = .absolute;
            style.left = .{ .cells = @floatFromInt(offset) };
            style.top = .{ .cells = 0 };
            style.width = .{ .cells = @floatFromInt(size) };
            style.height = .{ .cells = @floatFromInt(self.delegate.header_row_height) };
            style.white_space = .nowrap;
            style.overflow = .hidden;
            style.text_overflow = .ellipsis;
            style.bold = true;
            try applyStyle(cell, style);
        }
    }

    fn ensureDom(self: *Table, doc: *ui.Document, parent: *ui.Node) !void {
        if (self.doc) |old_doc| {
            if (old_doc != doc) {
                self.dom_node = null;
                self.header_node = null;
                self.parent = null;
                @memset(self.header_cells, null);
                self.doc = null;
            }
        }
        if (self.dom_node == null) {
            const root = try doc.createElement(.div);
            try root.setStyle(.{
                .position = .absolute,
                .white_space = .nowrap,
                .overflow = .hidden,
            });
            _ = try parent.appendChild(root);
            const header = try doc.createElement(.div);
            try header.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .white_space = .nowrap,
                .overflow = .hidden,
            });
            _ = try root.appendChild(header);
            self.dom_node = root;
            self.header_node = header;
            for (self.columns, 0..) |column, index| {
                const cell = try doc.createElement(.div);
                var attribute_buffer: [32]u8 = undefined;
                const column_index = try std.fmt.bufPrint(&attribute_buffer, "{d}", .{index});
                try cell.setAttribute("data-col-index", column_index);
                try cell.setTextContent(column.label);
                try cell.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = 0 },
                    .height = .{ .cells = @floatFromInt(self.delegate.header_row_height) },
                    .white_space = .nowrap,
                    .overflow = .hidden,
                    .text_overflow = .ellipsis,
                    .bold = true,
                });
                _ = try header.appendChild(cell);
                self.header_cells[index] = cell;
            }
            self.doc = doc;
            self.parent = parent;
        } else if (self.parent != parent) {
            _ = try parent.appendChild(self.dom_node.?);
            self.parent = parent;
        }
    }

    fn updateRootGeometry(self: *Table, x: usize, y: usize, width: usize, height: usize) !void {
        const root = self.dom_node orelse return;
        var style = root.style();
        style.position = .absolute;
        style.left = .{ .cells = @floatFromInt(x) };
        style.top = .{ .cells = @floatFromInt(y) };
        style.width = .{ .cells = @floatFromInt(width) };
        style.height = .{ .cells = @floatFromInt(height) };
        style.white_space = .nowrap;
        style.overflow = .hidden;
        try applyStyle(root, style);
        try self.syncHeaderGeometry();
    }

    /// Terminal replacement for the browser container + List layout call.
    /// Renders the header and delegates rows to the existing retained
    /// `ListView` row host. `rect` is in viewport cells.
    pub fn renderDom(
        self: *Table,
        doc: *ui.Document,
        parent: *ui.Node,
        rect: ui.Rect,
        background: ?ui.Color,
    ) !void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0) return;

        try self.ensureDom(doc, parent);
        if (!self.laid_out or self.cached_width != width or self.cached_height != height) {
            try self.layout(height, width);
        }
        // `rect` is in viewport coordinates (matching ListView.renderDom),
        // while an absolutely positioned DOM child is relative to its parent.
        var mount_x = x;
        var mount_y = y;
        if (doc.defaultView()) |window| {
            try window.ensureLayout();
            const origin = parent.boundingRect();
            mount_x = x -| origin.x.snap();
            mount_y = y -| origin.y.snap();
        }
        try self.updateRootGeometry(mount_x, mount_y, width, height);

        const list_height = height -| self.delegate.header_row_height;
        const list_rect = ui.Rect.fromFloats(
            @floatFromInt(x),
            @floatFromInt(y + self.delegate.header_row_height),
            @floatFromInt(width),
            @floatFromInt(list_height),
        );
        try self.list.renderDom(doc, self.dom_node.?, list_rect, background);
    }
};
