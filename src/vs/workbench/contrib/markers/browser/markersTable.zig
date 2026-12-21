// Port of the portable table definitions/renderers in
// `src/vs/workbench/contrib/markers/browser/markersTable.ts`.
//
// Terminal adaptation: all cell columns share the WorkbenchTable/Table DOM
// renderer contract; table row heights and column minimum/maximum widths are
// cells rather than CSS pixels. Quick-fix rendering consumes the portable
// MarkersViewModel action state; code-action discovery and context menus
// remain later wiring layers.

const std = @import("std");
const ui = @import("ui");
const table_mod = @import("../../../../base/browser/ui/table/tableWidget.zig");
const markers = @import("../../../../platform/markers/common/markers.zig");
const model_mod = @import("./markersModel.zig");
const filter_mod = @import("./markersFilterOptions.zig");

pub const severity_template_id: usize = 101;
pub const code_template_id: usize = 102;
pub const message_template_id: usize = 103;
pub const file_template_id: usize = 104;
pub const source_template_id: usize = 105;

pub const header_row_height: usize = 1;
pub const row_height: f64 = 1;

var project_context: u8 = 0;
var delegate_context: u8 = 0;

fn projectRow(_: *anyopaque, row: table_mod.Element) table_mod.Element {
    return row;
}

fn rowHeight(_: *anyopaque, _: table_mod.Element) f64 {
    return row_height;
}

pub fn delegate() table_mod.TableVirtualDelegate {
    return .{
        .context = @ptrCast(&delegate_context),
        .get_height = rowHeight,
        .header_row_height = header_row_height,
    };
}

pub const markers_table_columns = [_]table_mod.TableColumn{
    .{
        .label = "",
        .template_id = severity_template_id,
        .project_context = @ptrCast(&project_context),
        .project = projectRow,
        .weight = 0,
        .minimum_width = 4,
        .maximum_width = 4,
    },
    .{
        .label = "Code",
        .template_id = code_template_id,
        .project_context = @ptrCast(&project_context),
        .project = projectRow,
        .weight = 1,
        .minimum_width = 8,
        .maximum_width = 30,
    },
    .{
        .label = "Message",
        .template_id = message_template_id,
        .project_context = @ptrCast(&project_context),
        .project = projectRow,
        .weight = 4,
        .minimum_width = 10,
    },
    .{
        .label = "File",
        .template_id = file_template_id,
        .project_context = @ptrCast(&project_context),
        .project = projectRow,
        .weight = 2,
        .minimum_width = 10,
    },
    .{
        .label = "Source",
        .template_id = source_template_id,
        .project_context = @ptrCast(&project_context),
        .project = projectRow,
        .weight = 1,
        .minimum_width = 8,
        .maximum_width = 30,
    },
};

pub const RendererContext = struct {
    view_model: ?*@import("./markersTreeViewer.zig").MarkersViewModel = null,
    labels: ?@import("../../../../platform/label/common/label.zig").ILabelService = null,
};

const SeverityTemplate = struct {
    allocator: std.mem.Allocator,
    icon: *ui.Node,
    quick_fix: *ui.Node,
};

const TextTemplate = struct {
    allocator: std.mem.Allocator,
    node: *ui.Node,
};

fn rowBackground(details: ui.RowDetails) ?ui.Color {
    if (!details.selected) return null;
    return if (details.focused) .{ .r = 38, .g = 79, .b = 120 } else .{ .r = 32, .g = 34, .b = 40 };
}

fn applyBackground(node: *ui.Node, details: ui.RowDetails) !void {
    var style = node.style();
    style.background = rowBackground(details);
    try node.setStyle(style);
}

fn makeTextNode(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const node = try doc.createElement(.div);
    try node.setStyle(.{
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .hidden,
        .white_space = .nowrap,
        .text_overflow = .ellipsis,
    });
    _ = try parent.appendChild(node);
    return node;
}

fn severityTemplate(context: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    _ = context;
    const doc = container.ownerDocument();
    const template = try doc.allocator.create(SeverityTemplate);
    errdefer doc.allocator.destroy(template);
    const icon = try makeTextNode(doc, container);
    try icon.setStyle(.{ .display = .inline_block, .width = .{ .cells = 2 }, .flex_shrink = 0, .overflow = .hidden, .white_space = .nowrap, .text_overflow = .ellipsis });
    const quick_fix = try makeTextNode(doc, container);
    try quick_fix.setStyle(.{ .display = .inline_block, .width = .{ .cells = 2 }, .flex_shrink = 0, .overflow = .hidden, .white_space = .nowrap, .text_overflow = .ellipsis });
    template.* = .{ .allocator = doc.allocator, .icon = icon, .quick_fix = quick_fix };
    return @ptrCast(template);
}

fn disposeSeverityTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
    const template: *SeverityTemplate = @ptrCast(@alignCast(template_ptr));
    template.allocator.destroy(template);
}

fn severityGlyph(severity: u32) []const u8 {
    return switch (severity) {
        markers.MarkerSeverity.Error => "✖",
        markers.MarkerSeverity.Warning => "⚠",
        markers.MarkerSeverity.Info => "ℹ",
        else => "·",
    };
}

fn severityColor(severity: u32) ui.Color {
    return switch (severity) {
        markers.MarkerSeverity.Error => .{ .r = 241, .g = 76, .b = 76 },
        markers.MarkerSeverity.Warning => .{ .r = 204, .g = 167, .b = 0 },
        markers.MarkerSeverity.Info => .{ .r = 55, .g = 148, .b = 255 },
        else => .{ .r = 138, .g = 138, .b = 138 },
    };
}

fn severityElement(context: *anyopaque, element: table_mod.Element, _: usize, template_ptr: *anyopaque, details: ui.RowDetails) anyerror!void {
    const ctx: *const RendererContext = @ptrCast(@alignCast(context));
    const item: *const model_mod.MarkerTableItem = @ptrCast(@alignCast(element));
    const template: *SeverityTemplate = @ptrCast(@alignCast(template_ptr));
    try template.icon.setTextContent(severityGlyph(item.marker.severity));
    try template.icon.setStyle(.{ .display = .inline_block, .color = severityColor(item.marker.severity), .width = .{ .cells = 2 }, .flex_shrink = 0, .overflow = .hidden, .white_space = .nowrap, .text_overflow = .ellipsis });
    var quick_fix_enabled = false;
    if (ctx.view_model) |view_model| {
        if (view_model.get(item.marker)) |state| quick_fix_enabled = state.quick_fix_action.enabled;
    }
    try template.quick_fix.setTextContent(if (quick_fix_enabled) "💡" else "");
    try applyBackground(template.icon, details);
    try applyBackground(template.quick_fix, details);
}

fn textTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
    const doc = container.ownerDocument();
    const template = try doc.allocator.create(TextTemplate);
    errdefer doc.allocator.destroy(template);
    template.* = .{ .allocator = doc.allocator, .node = try makeTextNode(doc, container) };
    return @ptrCast(template);
}

fn disposeTextTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
    const template: *TextTemplate = @ptrCast(@alignCast(template_ptr));
    template.allocator.destroy(template);
}

fn codeElement(context: *anyopaque, element: table_mod.Element, _: usize, template_ptr: *anyopaque, details: ui.RowDetails) anyerror!void {
    _ = context;
    const item: *const model_mod.MarkerTableItem = @ptrCast(@alignCast(element));
    const template: *TextTemplate = @ptrCast(@alignCast(template_ptr));
    var buffer: [512]u8 = undefined;
    const text = if (item.marker.source) |source| blk: {
        if (item.marker.code) |code| break :blk std.fmt.bufPrint(&buffer, "{s} ({s})", .{ source, code }) catch source;
        break :blk source;
    } else if (item.marker.code) |code| code else "-";
    try template.node.setTextContent(text);
    try applyBackground(template.node, details);
}

fn messageElement(context: *anyopaque, element: table_mod.Element, _: usize, template_ptr: *anyopaque, details: ui.RowDetails) anyerror!void {
    _ = context;
    const item: *const model_mod.MarkerTableItem = @ptrCast(@alignCast(element));
    const template: *TextTemplate = @ptrCast(@alignCast(template_ptr));
    try template.node.setTextContent(item.marker.message);
    try applyBackground(template.node, details);
}

fn fileElement(context: *anyopaque, element: table_mod.Element, _: usize, template_ptr: *anyopaque, details: ui.RowDetails) anyerror!void {
    const item: *const model_mod.MarkerTableItem = @ptrCast(@alignCast(element));
    const template: *TextTemplate = @ptrCast(@alignCast(template_ptr));
    var buffer: [1024]u8 = undefined;
    const ctx: *const RendererContext = @ptrCast(@alignCast(context));
    const relative = if (ctx.labels) |labels| try labels.getUriLabel(template.allocator, item.marker.resource.toUri(), .{ .relative = true }) else null;
    defer if (relative) |owned| template.allocator.free(owned);
    const label = relative orelse item.marker.resource.path;
    const text = std.fmt.bufPrint(&buffer, "{s} {d}:{d}", .{
        label,
        item.marker.start_line_number,
        item.marker.start_column,
    }) catch label;
    try template.node.setTextContent(text);
    try applyBackground(template.node, details);
}

fn sourceElement(context: *anyopaque, element: table_mod.Element, _: usize, template_ptr: *anyopaque, details: ui.RowDetails) anyerror!void {
    _ = context;
    const item: *const model_mod.MarkerTableItem = @ptrCast(@alignCast(element));
    const template: *TextTemplate = @ptrCast(@alignCast(template_ptr));
    try template.node.setTextContent(item.marker.source orelse "");
    try applyBackground(template.node, details);
}

pub fn renderers(context: *const RendererContext) [5]table_mod.TableRenderer {
    return .{
        .{
            .context = @constCast(context),
            .template_id = severity_template_id,
            .render_template = severityTemplate,
            .render_element = severityElement,
            .dispose_template = disposeSeverityTemplate,
        },
        .{
            .context = @constCast(context),
            .template_id = code_template_id,
            .render_template = textTemplate,
            .render_element = codeElement,
            .dispose_template = disposeTextTemplate,
        },
        .{
            .context = @constCast(context),
            .template_id = message_template_id,
            .render_template = textTemplate,
            .render_element = messageElement,
            .dispose_template = disposeTextTemplate,
        },
        .{
            .context = @constCast(context),
            .template_id = file_template_id,
            .render_template = textTemplate,
            .render_element = fileElement,
            .dispose_template = disposeTextTemplate,
        },
        .{
            .context = @constCast(context),
            .template_id = source_template_id,
            .render_template = textTemplate,
            .render_element = sourceElement,
            .dispose_template = disposeTextTemplate,
        },
    };
}

/// Standalone table owner used before wiring the Problems view: owns the
/// WorkbenchTable, normalized MarkerTableItems and reset projection.
pub const MarkersTable = struct {
    allocator: std.mem.Allocator,
    table: *table_mod.Table,
    renderer_context: RendererContext,
    items: []model_mod.MarkerTableItem = &.{},

    pub fn init(allocator: std.mem.Allocator, context: RendererContext) !*MarkersTable {
        const self = try allocator.create(MarkersTable);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .table = undefined, .renderer_context = context };
        const cell_renderers = renderers(&self.renderer_context);
        self.table = try table_mod.Table.initWithOptions(
            allocator,
            delegate(),
            &markers_table_columns,
            &cell_renderers,
            .{},
        );
        return self;
    }

    pub fn deinit(self: *MarkersTable) void {
        self.table.deinit();
        for (self.items) |*item| item.deinit(self.allocator);
        if (self.items.len > 0) self.allocator.free(self.items);
        self.allocator.destroy(self);
    }

    pub fn reset(
        self: *MarkersTable,
        options: *const filter_mod.FilterOptions,
        resources: []const *model_mod.ResourceMarkers,
    ) !void {
        const new_items = try options.filterMarkers(self.allocator, resources, .{ .table = self.renderer_context.labels });
        errdefer {
            for (new_items) |*item| item.deinit(self.allocator);
            self.allocator.free(new_items);
        }
        const elements = try self.allocator.alloc(table_mod.Element, new_items.len);
        defer self.allocator.free(elements);
        for (new_items, 0..) |*item, index| elements[index] = @ptrCast(item);
        try self.table.splice(0, self.table.length(), elements);
        const old = self.items;
        self.items = new_items;
        for (old) |*item| item.deinit(self.allocator);
        if (old.len > 0) self.allocator.free(old);
    }

    pub fn render(self: *MarkersTable, doc: *ui.Document, parent: *ui.Node, rect: ui.Rect, background: ?ui.Color) !void {
        try self.table.renderDom(doc, parent, rect, background);
    }

    pub fn length(self: *const MarkersTable) usize {
        return self.table.length();
    }

    pub fn setSelection(self: *MarkersTable, index: ?usize) void {
        if (index) |value| {
            const selection = [_]usize{value};
            self.table.setSelection(&selection);
        } else {
            self.table.setSelection(&.{});
        }
    }

    pub fn setFocus(self: *MarkersTable, index: ?usize) void {
        if (index) |value| {
            const focus = [_]usize{value};
            self.table.setFocus(&focus);
        } else {
            self.table.setFocus(&.{});
        }
    }

    pub fn setFocused(self: *MarkersTable, focused: bool) void {
        self.table.setDomFocus(focused);
    }

    pub fn setScrollTop(self: *MarkersTable, top: f64) void {
        self.table.setScrollTop(top);
    }

    pub fn scrollTop(self: *const MarkersTable) f64 {
        return self.table.scrollTop();
    }

    pub fn setScrollbarStyle(self: *MarkersTable, track_color: ?ui.Color, thumb_color: ui.Color, hover_color: ?ui.Color, active_color: ?ui.Color) void {
        self.table.setScrollbarStyle(track_color, thumb_color, hover_color, active_color);
    }
};
