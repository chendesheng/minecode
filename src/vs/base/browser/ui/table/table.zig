// Port of the portable table contracts in
// `src/vs/base/browser/ui/table/table.ts`.
//
// A table row's cells use the same `IListRenderer` contract as a list row, so
// cell renderers reuse `list.DomRenderer`. Column callbacks carry an explicit
// context because Zig has no method closures.

const event = @import("../../../common/event.zig");
const list = @import("../list/list.zig");

pub const Element = list.Element;

/// Port of `ITableColumn<TRow, TCell>`.
pub const TableColumn = struct {
    label: []const u8,
    template_id: usize,
    project_context: *anyopaque,
    project: *const fn (context: *anyopaque, row: Element) Element,
    tooltip: ?[]const u8 = null,
    /// Upstream orders columns by a numeric weight. Terminal widths are whole
    /// cells, so the weight is the initial cell extent used to seed the
    /// header SplitView's proportions.
    weight: usize = 1,
    minimum_width: ?usize = null,
    maximum_width: ?usize = null,
    on_did_change_width_constraints: ?*event.Emitter(void) = null,

    pub fn projectCell(self: *const TableColumn, row: Element) Element {
        return self.project(self.project_context, row);
    }
};

/// Port of `ITableVirtualDelegate<TRow>`.
pub const TableVirtualDelegate = struct {
    context: *anyopaque,
    get_height: *const fn (context: *anyopaque, row: Element) f64,
    /// Upstream `headerRowHeight` is measured in CSS pixels; the terminal
    /// measures it in cells.
    header_row_height: usize = 1,

    pub fn height(self: TableVirtualDelegate, row: Element) f64 {
        return self.get_height(self.context, row);
    }
};

/// Port of `ITableRenderer<TCell, TTemplateData>`, which extends
/// `IListRenderer`. Cell templates have the same lifetime and callbacks as
/// list row templates.
pub const TableRenderer = list.DomRenderer;
