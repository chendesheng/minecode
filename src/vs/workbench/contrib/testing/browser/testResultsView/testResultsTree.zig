// Port of OutputPeekTree in
// src/vs/workbench/contrib/testing/browser/testResultsView/testResultsTree.ts.
// The shared ObjectTree retains identities and collapse state. Browser
// compression, context menus and coverage nodes are not yet ported.
//
// Terminal adaptation: the tree keeps its range map, scrolling, selection,
// focus, hover and activation, and only the visible row surface is a `ui`
// DOM subtree inside a `ui.ScrollView` (`renderDom`). The cell renderer passed
// to the shared tree is a no-op; rows are painted by the body surface.
const std = @import("std");
const icon_presentation = @import("../../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const types = @import("../../common/testTypes.zig");
const Result = @import("../../common/testResult.zig").LiveTestResult;
const Results = @import("../../common/testResultService.zig").TestResultService;
const subject = @import("testResultsSubject.zig");
const Row = @import("../../../../../base/browser/ui/list/list.zig").Row;
const dom_view_surface = @import("../../../../../base/browser/ui/domViewSurface.zig");
const Allocator = std.mem.Allocator;

const row_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const focused_selection_background = ui.Color{ .r = 4, .g = 57, .b = 94 };
const unfocused_selection_background = ui.Color{ .r = 55, .g = 55, .b = 61 };
const hover_background = ui.Color{ .r = 42, .g = 45, .b = 46 };
const text_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
const passed_foreground = ui.Color{ .r = 89, .g = 196, .b = 102 };
const failed_foreground = ui.Color{ .r = 242, .g = 109, .b = 109 };
const pending_foreground = ui.Color{ .r = 170, .g = 170, .b = 170 };

/// Cells per tree depth. The terminal unit for the shared tree's fixed indent.
const indent_cells: usize = 2;

pub const Element = struct {
    id: []const u8,
    kind: enum { older, run, task, test_case, message },
    result: ?*Result = null,
    task_index: usize = 0,
    test_id: []const u8 = "",
    message_index: usize = 0,

    pub fn inspect(self: *const Element) ?subject.InspectSubject {
        const result = self.result orelse return null;
        return switch (self.kind) {
            .task => .{ .task = .{ .result = result, .task_index = self.task_index } },
            .test_case => blk: {
                const item = result.items.get(self.test_id) orelse break :blk null;
                for (item.tasks.items[self.task_index].messages.items, 0..) |message, index| {
                    if (types.integer(message, "type") == 0) break :blk .{ .message = .{ .result = result, .task_index = self.task_index, .test_id = self.test_id, .message_index = index } };
                }
                break :blk .{ .test_output = .{ .result = result, .task_index = self.task_index, .test_id = self.test_id } };
            },
            .message => .{ .message = .{ .result = result, .task_index = self.task_index, .test_id = self.test_id, .message_index = self.message_index } },
            else => null,
        };
    }

    fn label(self: *const Element) []const u8 {
        const result = self.result orelse return "Older results";
        return switch (self.kind) {
            .run => "Test run",
            .task => if (result.tasks.items[self.task_index].name.len > 0) result.tasks.items[self.task_index].name else "Test run",
            .test_case => subject.label(result, self.test_id),
            .message => blk: {
                const item = result.items.get(self.test_id) orelse break :blk "";
                const message = item.tasks.items[self.task_index].messages.items[self.message_index];
                const raw = types.field(message, "message");
                const text = if (raw == .string) raw.string else types.string(raw, "value") orelse "";
                break :blk text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
            },
            .older => "Older results",
        };
    }

    fn state(self: *const Element) types.TestResultState {
        const result = self.result orelse return .unset;
        return switch (self.kind) {
            .task => if (result.tasks.items[self.task_index].running) .running else .unset,
            .test_case => if (result.items.get(self.test_id)) |item| item.tasks.items[self.task_index].state else .unset,
            .message => .failed,
            .run => if (result.completed_at == null) .running else .unset,
            .older => .unset,
        };
    }
};

pub const Tree = @import("../../../../../base/browser/ui/tree/objectTree.zig").ObjectTree(*Element);

/// Per-row paint state owned by the shared tree/list, passed through to the DOM
/// row builder. The owner keeps selection/focus/hover; this is a read-only
/// snapshot for one paint.
const RowDetails = struct {
    selected: bool = false,
    focused: bool = false,
    hovered: bool = false,
    sticky: bool = false,
    sticky_focused: bool = false,
    sticky_hovered: bool = false,
    sticky_last: bool = false,
};

pub const OutputPeekTree = struct {
    allocator: Allocator,
    results: *Results,
    icons: ?icon_presentation.IIconPresenter = null,
    tree: *Tree,
    elements: std.StringHashMapUnmanaged(*Element) = .empty,
    /// Retained body surface for the virtualized row body. Rows are `ui` nodes
    /// inside a `ScrollView`; the grid is only the blit target.
    dom_body: ?dom_view_surface.BodySurface = null,
    scroll_view: ui.ScrollView = undefined,

    pub fn init(a: Allocator, results: *Results) !OutputPeekTree {
        // Rows are DOM; the shared tree still requires a cell renderer slot.
        const tree = try Tree.init(a, "testResultsTree", .{ .context = @constCast(&{}), .render = renderCellRow }, false, .{});
        return .{ .allocator = a, .results = results, .tree = tree };
    }

    pub fn deinit(self: *OutputPeekTree) void {
        if (self.dom_body) |*body| body.deinit();
        self.tree.deinit();
        var iterator = self.elements.valueIterator();
        while (iterator.next()) |entry| self.destroy(entry.*);
        self.elements.deinit(self.allocator);
    }

    fn destroy(self: *OutputPeekTree, element: *Element) void {
        self.allocator.free(element.id);
        self.allocator.destroy(element);
    }

    fn getOrCreate(self: *OutputPeekTree, data: Element) !*Element {
        if (self.elements.get(data.id)) |element| return element;
        const element = try self.allocator.create(Element);
        errdefer self.allocator.destroy(element);
        const id = try self.allocator.dupe(u8, data.id);
        errdefer self.allocator.free(id);
        element.* = data;
        element.id = id;
        try self.elements.put(self.allocator, id, element);
        return element;
    }

    fn identity(_: *anyopaque, node: *Element) []const u8 {
        return node.id;
    }

    pub fn refresh(self: *OutputPeekTree) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const selected = self.tree.view.selectedElement();
        var roots: std.ArrayList(Tree.Element) = .empty;
        var older: std.ArrayList(Tree.Element) = .empty;
        var index = self.results.runs.count();
        var latest = true;
        while (index > 0) {
            index -= 1;
            const run = self.results.runs.values()[index];
            if (run.tasks.items.len == 0) continue;
            const children = try self.resultChildren(a, run);
            if (latest) {
                try roots.appendSlice(a, children);
                latest = false;
            } else {
                const element = try self.getOrCreate(.{ .id = run.id, .kind = .run, .result = run });
                try older.append(a, .{ .element = element, .children = children, .collapsible = true, .collapsed = if (self.tree.hasElement(element)) null else true });
            }
        }
        if (older.items.len > 0) {
            const node = try self.getOrCreate(.{ .id = "older", .kind = .older });
            try roots.append(a, .{ .element = node, .children = older.items, .collapsible = true, .collapsed = if (self.tree.hasElement(node)) null else true });
        }
        try self.tree.model.setChildrenWithOptions(null, roots.items, .{ .diff_identity_provider = .{ .context = self, .get_id = identity }, .diff_depth = std.math.maxInt(usize) });
        try self.tree.view.refresh();
        if (selected) |element| if (self.tree.hasElement(element)) self.tree.view.setSelectionNodeNoReveal(self.tree.model.getNode(element) catch null);
        // Prune discarded history only after the tree detached its nodes.
        var removed: std.ArrayList([]const u8) = .empty;
        var iterator = self.elements.iterator();
        while (iterator.next()) |entry| {
            if (!self.tree.hasElement(entry.value_ptr.*)) try removed.append(a, entry.key_ptr.*);
        }
        for (removed.items) |id| self.destroy(self.elements.fetchRemove(id).?.value);
    }

    fn resultChildren(self: *OutputPeekTree, a: Allocator, run: *Result) ![]const Tree.Element {
        const tasks = try a.alloc(Tree.Element, run.tasks.items.len);
        for (tasks, 0..) |*task, task_index| {
            const task_node = try self.getOrCreate(.{ .id = try std.fmt.allocPrint(a, "{s}/task/{d}", .{ run.id, task_index }), .kind = .task, .result = run, .task_index = task_index });
            var tests: std.ArrayList(Tree.Element) = .empty;
            for (run.items.values()) |item| {
                if (task_index >= item.tasks.items.len) continue;
                const state = item.tasks.items[task_index];
                if (@backingInt(state.state) < @backingInt(types.TestResultState.running) and state.messages.items.len == 0) continue;
                const test_node = try self.getOrCreate(.{ .id = try std.fmt.allocPrint(a, "{s}/test/{d}/{s}", .{ run.id, task_index, item.id }), .kind = .test_case, .result = run, .task_index = task_index, .test_id = item.id });
                var messages: std.ArrayList(Tree.Element) = .empty;
                for (state.messages.items, 0..) |message, message_index| {
                    if (types.integer(message, "type") != 0) continue;
                    const message_node = try self.getOrCreate(.{ .id = try std.fmt.allocPrint(a, "{s}/message/{d}/{d}/{s}", .{ run.id, task_index, message_index, item.id }), .kind = .message, .result = run, .task_index = task_index, .test_id = item.id, .message_index = message_index });
                    try messages.append(a, .{ .element = message_node });
                }
                try tests.append(a, .{ .element = test_node, .children = messages.items, .collapsible = messages.items.len > 0, .collapsed = if (self.tree.hasElement(test_node)) null else false });
            }
            task.* = .{ .element = task_node, .children = tests.items, .collapsible = true, .collapsed = if (self.tree.hasElement(task_node)) null else false };
        }
        return tasks;
    }

    pub fn renderedItem(self: *OutputPeekTree, index: usize) ?*Element {
        if (index >= self.tree.view.rendered.items.len) return null;
        return self.tree.view.rendered.items[index].element;
    }

    pub fn select(self: *OutputPeekTree, element: *Element) void {
        self.tree.view.setSelectionNode(self.tree.model.getNode(element) catch null);
    }

    pub fn firstTask(self: *OutputPeekTree) ?*Element {
        const count = self.tree.count();
        for (0..count) |index| if (self.renderedItem(index)) |item| {
            if (item.kind == .task) return item;
        };
        return null;
    }

    /// The shared tree's cell renderer contract. Rows are DOM (`renderDom`), so
    /// no cells are painted through this path.
    fn renderCellRow(_: *anyopaque, _: *const Row, _: *const Tree.Model.Node) void {}

    fn bodySurface(self: *OutputPeekTree) *dom_view_surface.BodySurface {
        if (self.dom_body == null) self.dom_body = dom_view_surface.BodySurface.init(self.allocator);
        return &self.dom_body.?;
    }

    /// Builds the visible rows plus the sticky-scroll overlay as `ui` nodes and
    /// blits the surface into `grid`. Selection, hover, focus, scrolling and
    /// hit testing stay in the shared tree/list.
    pub fn renderDom(self: *OutputPeekTree, grid: *ui.CellGrid, rect: ui.Rect) !void {
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width == 0 or height == 0) return;

        const view = self.tree.view;
        view.prepareRender(rect);
        const list_view = &view.widget.view;
        const total = self.tree.count();
        const body = self.bodySurface();
        const doc = try body.begin(width, height, row_background) orelse return;
        const root = doc.root.?;

        const scroll_top = ui.cell.snap(list_view.scroll_top);
        try self.scroll_view.init(doc, root, .{
            .width = width,
            .height = height,
            .content_height = total,
            .initial_scroll = @min(scroll_top, total),
            // The tree's cell path painted full-width rows and no bar; keep
            // that output and leave wheel handling with the shared tree.
            .scrollbar = false,
            .background = row_background,
        });
        const content_width = self.scroll_view.viewportWidth();
        const guides = switch (view.options.render_indent_guides) {
            .none => false,
            .always => true,
            .on_hover => list_view.mouse_inside,
        };
        const start = @min(scroll_top, total);
        const end = @min(start + height, total);
        const selected = list_view.selection();
        const focused = list_view.focused;
        const hovered = list_view.hovered;
        var index = start;
        while (index < end) : (index += 1) {
            if (index >= view.rendered.items.len) break;
            const node = view.rendered.items[index];
            const element = node.element orelse continue;
            try self.appendRow(doc, self.scroll_view.contentNode(), node, element, @floatFromInt(index), 1, content_width, guides, .{
                .selected = selected != null and selected.? == index,
                .focused = focused,
                .hovered = hovered != null and hovered.? == index,
            });
        }

        const sticky = view.stickyScrollNodes();
        if (sticky.len > 0) {
            const overlay = try doc.createElement(.div);
            try overlay.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(content_width) },
                .height = .{ .cells = @floatFromInt(height) },
            });
            _ = try root.appendChild(overlay);
            var last_painted: ?usize = null;
            for (sticky, 0..) |entry, sticky_index| {
                const visible_top = @ceil(entry.position);
                const visible_bottom = @floor(entry.position + entry.height);
                if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(height))) continue;
                last_painted = sticky_index;
            }
            for (sticky, 0..) |entry, sticky_index| {
                const visible_top = @ceil(entry.position);
                const visible_bottom = @floor(entry.position + entry.height);
                if (visible_bottom <= 0 or visible_top >= @as(f64, @floatFromInt(height))) continue;
                const element = entry.node.element orelse continue;
                try self.appendRow(doc, overlay, entry.node, element, entry.position, entry.height, content_width, guides, .{
                    .sticky = true,
                    .sticky_focused = view.stickyScrollFocused() and view.stickyScrollFocus() == entry.node,
                    .sticky_hovered = view.stickyScrollHovered() != null and view.stickyScrollHovered().? == sticky_index,
                    .sticky_last = last_painted != null and last_painted.? == sticky_index,
                });
            }
        }

        try body.finish(grid, ui.cell.snap(rect.x), ui.cell.snap(rect.y), width, height);
    }

    /// Builds one tree row: indent guides, twistie, result glyph and label.
    /// Positions reproduce the previous cell renderer (one leading cell, then
    /// two cells per depth level, twistie, glyph and label).
    fn appendRow(
        self: *OutputPeekTree,
        doc: *ui.Document,
        parent: *ui.Node,
        node: *const Tree.Model.Node,
        element: *Element,
        top: f64,
        height: f64,
        width: usize,
        render_indent_guides: bool,
        details: RowDetails,
    ) !void {
        const sticky_highlight = details.sticky and (details.sticky_hovered or details.sticky_focused);
        var background = row_background;
        var bold = false;
        if (details.sticky) {
            if (sticky_highlight) {
                background = hover_background;
                bold = details.sticky_focused;
            }
        } else if (details.selected) {
            background = if (details.focused) focused_selection_background else unfocused_selection_background;
        } else if (details.hovered) {
            background = hover_background;
        }

        const row = try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = top },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = height },
            .overflow = .hidden,
            .background = background,
            .color = text_foreground,
            .bold = bold,
            .underline = details.sticky and details.sticky_last,
        });
        _ = try parent.appendChild(row);

        const indent_width = (node.depth -| 1) * indent_cells;
        var indent_text: std.ArrayList(u8) = .empty;
        defer indent_text.deinit(self.allocator);
        for (0..indent_width) |cell| {
            if (render_indent_guides and cell % indent_cells == 0) {
                try indent_text.appendSlice(self.allocator, "│");
            } else {
                try indent_text.append(self.allocator, ' ');
            }
        }
        const indent = try doc.createElement(.span);
        try indent.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        try indent.setTextContent(indent_text.items);
        _ = try row.appendChild(indent);

        const twistie = try doc.createElement(.span);
        try twistie.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        try twistie.setTextContent(if (node.collapsible) icon_presentation.disclosureGlyph(self.icons, !node.collapsed) else " ");
        _ = try row.appendChild(twistie);

        const state = element.state();
        const glyph: []const u8 = switch (state) {
            .passed => "✓",
            .failed, .errored => "×",
            .running => "▶",
            .queued => "◷",
            .skipped => "−",
            .unset => if (element.kind == .task or element.kind == .run or element.kind == .older) " " else "○",
        };
        const glyph_color: ui.Color = switch (state) {
            .passed => passed_foreground,
            .failed, .errored => failed_foreground,
            else => pending_foreground,
        };
        const glyph_node = try doc.createElement(.span);
        try glyph_node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width + 2) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = glyph_color,
        });
        try glyph_node.setTextContent(glyph);
        _ = try row.appendChild(glyph_node);

        const label = try doc.createElement(.span);
        try label.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width + 4) },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .pointer = .pointer,
        });
        try self.setSanitizedText(label, element.label());
        _ = try row.appendChild(label);
    }

    /// Result labels are raw output text in places; the previous cell renderer
    /// skipped terminal control sequences and mapped control characters to a
    /// space. Do the same before handing the string to the DOM text run.
    fn setSanitizedText(self: *OutputPeekTree, node: *ui.Node, text: []const u8) !void {
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(self.allocator);
        var index: usize = 0;
        while (index < text.len) {
            if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '[') {
                index += 2;
                while (index < text.len) {
                    const byte = text[index];
                    index += 1;
                    if (byte >= 0x40 and byte <= 0x7e) break;
                }
                continue;
            }
            if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == ']') {
                index += 2;
                while (index < text.len) {
                    if (text[index] == 0x07) {
                        index += 1;
                        break;
                    }
                    if (text[index] == 0x1b and index + 1 < text.len and text[index + 1] == '\\') {
                        index += 2;
                        break;
                    }
                    index += 1;
                }
                continue;
            }
            const decoded = ui.dom.decodeAt(text, index);
            if (decoded.len == 0) break;
            index += decoded.len;
            const cp: u21 = if (decoded.cp < 32 or decoded.cp == 127) ' ' else decoded.cp;
            var buffer: [4]u8 = undefined;
            const length = std.unicode.utf8Encode(cp, &buffer) catch continue;
            try value.appendSlice(self.allocator, buffer[0..length]);
        }
        try node.setTextContent(value.items);
    }
};

test "View: test results tree paints DOM rows, selection and hover" {
    const allocator = std.testing.allocator;
    var results = Results.init(allocator, std.testing.io);
    defer results.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = try results.create("run", .null, false);
    const task = try std.json.parseFromSliceLeaky(types.Value, a, "{\"id\":\"task\",\"name\":\"task\"}", .{});
    try run.addTask(task);
    const items = try std.json.parseFromSliceLeaky(types.Value, a, "[{\"extId\":\"ctrl\",\"label\":\"test\"}]", .{});
    try run.addTests("ctrl", items.array.items);
    try run.updateState("task", "ctrl", .passed, null);

    var tree = try OutputPeekTree.init(allocator, &results);
    defer tree.deinit();
    try tree.refresh();
    tree.tree.setFocus(true);
    tree.select(tree.renderedItem(0).?);

    var grid = try ui.CellGrid.init(allocator, 30, 6);
    defer grid.deinit();
    try tree.renderDom(&grid, .{ .x = 0, .y = 0, .w = 30, .h = 6 });

    const task_row = try grid.rowText(allocator, 0);
    defer allocator.free(task_row);
    try std.testing.expectEqualStrings(" ▾ ▶ task", std.mem.trimEnd(u8, task_row, " "));
    const test_row = try grid.rowText(allocator, 1);
    defer allocator.free(test_row);
    try std.testing.expectEqualStrings("     ✓ test", std.mem.trimEnd(u8, test_row, " "));

    // Focused selection paints the shared active-selection background.
    try std.testing.expectEqual(ui.cell.packColor(focused_selection_background), grid.bg[grid.index(0, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(row_background), grid.bg[grid.index(0, 1)]);

    // The row template is DOM under the scroll view: indent, twistie, glyph,
    // label, with a clickable label span.
    const content = treeContent(tree.dom_body.?.document().?);
    try std.testing.expectEqual(@as(usize, 2), contentChildren(content));
    try std.testing.expectEqual(ui.Pointer.pointer, firstRowLabel(content).style().pointer.?);

    // Hover stays owned by the tree; the row repaints with the hover color and
    // `onHover` indent guides appear.
    var hover = ui.MouseEvent{ .kind = .move, .x = 2, .y = 1 };
    try std.testing.expect(tree.tree.handleMouse(&hover));
    try tree.renderDom(&grid, .{ .x = 0, .y = 0, .w = 30, .h = 6 });
    try std.testing.expectEqual(ui.cell.packColor(hover_background), grid.bg[grid.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(1, 1)]);
    const hovered_row = try grid.rowText(allocator, 1);
    defer allocator.free(hovered_row);
    try std.testing.expectEqualStrings(" │   ✓ test", std.mem.trimEnd(u8, hovered_row, " "));
    try std.testing.expectEqual(ui.Pointer.pointer, firstRowLabel(treeContent(tree.dom_body.?.document().?)).style().pointer.?);
}

/// `root -> scroll view root -> viewport -> content`.
fn treeContent(doc: *ui.Document) *ui.Node {
    return doc.root.?.first_child.?.first_child.?.first_child.?;
}

fn firstRowLabel(content: *ui.Node) *ui.Node {
    return content.first_child.?.lastChild().?;
}

fn contentChildren(node: *const ui.Node) usize {
    var count: usize = 0;
    var child = node.first_child;
    while (child) |current| : (child = current.next) count += 1;
    return count;
}
