// Port of OutputPeekTree in
// src/vs/workbench/contrib/testing/browser/testResultsView/testResultsTree.ts.
// The shared CompressibleObjectTree retains identities, collapse state and
// compressed paths. Browser context menus and coverage nodes are not yet
// ported.
//
// Terminal adaptation: the tree keeps its range map, scrolling, selection,
// focus, hover, compression and activation, while reusable row templates are
// mounted through the shared tree DOM row host (`renderDom`).
const std = @import("std");
const icon_presentation = @import("../../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const types = @import("../../common/testTypes.zig");
const Result = @import("../../common/testResult.zig").LiveTestResult;
const Results = @import("../../common/testResultService.zig").TestResultService;
const subject = @import("testResultsSubject.zig");
const list = @import("../../../../../base/browser/ui/list/list.zig");
const ViewBody = @import("../../../../../base/browser/ui/viewBody.zig").ViewBody;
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

pub const Tree = @import("../../../../../base/browser/ui/tree/compressibleObjectTree.zig").CompressibleObjectTree(*Element);

pub const OutputPeekTree = struct {
    allocator: Allocator,
    results: *Results,
    icons: ?icon_presentation.IIconPresenter = null,
    tree: *Tree,
    elements: std.StringHashMapUnmanaged(*Element) = .empty,
    /// Retained body surface for the virtualized row body.
    body: ViewBody = .{},

    pub fn init(a: Allocator, results: *Results) !OutputPeekTree {
        // Rows are DOM; the shared tree still requires a cell renderer slot.
        // The upstream result tree is a compressed object tree.
        const tree = try Tree.init(a, "testResultsTree", true, .{});
        return .{ .allocator = a, .results = results, .tree = tree };
    }

    pub fn deinit(self: *OutputPeekTree) void {
        self.body.deinit();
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

    pub fn refresh(self: *OutputPeekTree) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const selected = self.tree.selectionElement();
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
                try older.append(a, .{ .element = element, .children = children, .collapsible = true, .incompressible = true, .collapsed = if (self.tree.has(element)) null else true });
            }
        }
        if (older.items.len > 0) {
            const node = try self.getOrCreate(.{ .id = "older", .kind = .older });
            try roots.append(a, .{ .element = node, .children = older.items, .collapsible = true, .incompressible = true, .collapsed = if (self.tree.has(node)) null else true });
        }
        try self.tree.setChildren(null, roots.items);
        if (selected) |element| if (self.tree.has(element)) self.tree.setSelectionElementNoReveal(element);
        // Prune discarded history only after the tree detached its nodes.
        var removed: std.ArrayList([]const u8) = .empty;
        var iterator = self.elements.iterator();
        while (iterator.next()) |entry| {
            if (!self.tree.has(entry.value_ptr.*)) try removed.append(a, entry.key_ptr.*);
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
                try tests.append(a, .{ .element = test_node, .children = messages.items, .collapsible = messages.items.len > 0, .incompressible = true, .collapsed = if (self.tree.has(test_node)) null else false });
            }
            task.* = .{ .element = task_node, .children = tests.items, .collapsible = true, .collapsed = if (self.tree.has(task_node)) null else false };
        }
        return tasks;
    }

    pub fn renderedItem(self: *OutputPeekTree, index: usize) ?*Element {
        const elements = self.renderedElements(index);
        return if (elements.len == 0) null else elements[elements.len - 1];
    }

    /// The raw elements represented by one rendered compressed row. The last
    /// element is what upstream's `DefaultElementMapper` exposes as the
    /// selected/activated value; tests that look up a logical test case in a
    /// row compressed with its message must inspect the whole chain.
    pub fn renderedElements(self: *const OutputPeekTree, index: usize) []const *Element {
        const node = self.tree.renderedNode(index) orelse return &.{};
        const compressed = node.element orelse return &.{};
        return compressed.elements;
    }

    pub fn select(self: *OutputPeekTree, element: *Element) void {
        self.tree.setSelectionElement(element);
    }

    pub fn firstTask(self: *OutputPeekTree) ?*Element {
        const count = self.tree.count();
        for (0..count) |index| if (self.renderedItem(index)) |item| {
            if (item.kind == .task) return item;
        };
        return null;
    }

    /// Builds the tree's visible rows, sticky rows and compressed paths through
    /// the shared tree DOM row host. Selection, hover, focus, scrolling and
    /// hit testing stay in the shared tree/list.
    pub fn renderDom(self: *OutputPeekTree, rect: ui.Rect) !void {
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        self.tree.setDomRenderer(outputPeekTreeDomRenderer(self));
        const root = try self.body.layout(rect.x.snap(), rect.y.snap(), width, height, row_background);
        try self.tree.renderDom(root.ownerDocument(), root, rect, row_background);
    }

    const OutputPeekDomTemplate = struct {
        surface: *ui.Node,
        indent: *ui.Node,
        twistie: *ui.Node,
        glyph: *ui.Node,
        label: *ui.Node,
        description: *ui.Node,
    };

    fn outputPeekTreeDomRenderer(self: *OutputPeekTree) list.DomRenderer {
        return .{
            .context = self,
            .template_id = 0,
            .render_template = renderOutputPeekTemplate,
            .render_element = renderOutputPeekElement,
            .dispose_template = disposeOutputPeekTemplate,
        };
    }

    fn disposeOutputPeekTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *OutputPeekDomTemplate = @ptrCast(@alignCast(template_ptr));
        template.surface.ownerDocument().allocator.destroy(template);
    }

    fn renderOutputPeekTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(OutputPeekDomTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try doc.createElement(.div);
        try surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
        });
        _ = try container.appendChild(surface);

        const indent = try createDomRun(doc, surface);
        const twistie = try createDomRun(doc, surface);
        const glyph = try createDomRun(doc, surface);
        const label = try createDomRun(doc, surface);
        const description = try createDomRun(doc, surface);
        try description.setStyle(.{ .display = .none });
        template.* = .{
            .surface = surface,
            .indent = indent,
            .twistie = twistie,
            .glyph = glyph,
            .label = label,
            .description = description,
        };
        return @ptrCast(template);
    }

    /// Updates one tree row: indent guides, twistie, result glyph and label.
    /// Compressed chains follow the upstream renderer: when the last element
    /// is a task/message, the preceding element supplies the row and the last
    /// element supplies its description.
    fn renderOutputPeekElement(
        context: *anyopaque,
        element: list.Element,
        _: usize,
        template_ptr: *anyopaque,
        details: list.DomRowDetails,
    ) anyerror!void {
        const self: *OutputPeekTree = @ptrCast(@alignCast(context));
        const template: *OutputPeekDomTemplate = @ptrCast(@alignCast(template_ptr));
        const node: *const Tree.Node = @ptrCast(@alignCast(element));
        const compressed = node.element orelse return;
        const chain = compressed.elements;
        if (chain.len == 0) return;
        var base = chain[chain.len - 1];
        var subject_element: ?*Element = null;
        if ((base.kind == .task or base.kind == .message) and chain.len >= 2) {
            subject_element = base;
            base = chain[chain.len - 2];
        }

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
        try template.surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = background,
            .color = text_foreground,
            .bold = bold,
            .underline = details.sticky and details.sticky_last,
        });

        const indent_width = (node.depth -| 1) * indent_cells;
        var indent_text: std.ArrayList(u8) = .empty;
        defer indent_text.deinit(self.allocator);
        for (0..indent_width) |cell| {
            if (details.render_indent_guides and cell % indent_cells == 0) {
                try indent_text.appendSlice(self.allocator, "│");
            } else {
                try indent_text.append(self.allocator, ' ');
            }
        }
        try template.indent.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        try setDomRunText(template.indent, indent_text.items);

        try template.twistie.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        try setDomRunText(
            template.twistie,
            if (node.collapsible) icon_presentation.disclosureGlyph(self.icons, !node.collapsed) else " ",
        );

        const state = base.state();
        const glyph: []const u8 = switch (state) {
            .passed => "✓",
            .failed, .errored => "×",
            .running => "▶",
            .queued => "◷",
            .skipped => "−",
            .unset => if (base.kind == .task or base.kind == .run or base.kind == .older) " " else "○",
        };
        const glyph_color: ui.Color = switch (state) {
            .passed => passed_foreground,
            .failed, .errored => failed_foreground,
            else => pending_foreground,
        };
        try template.glyph.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width + 2) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = glyph_color,
        });
        try setDomRunText(template.glyph, glyph);

        const label_left = 1 + indent_width + 4;
        var label_text: std.ArrayList(u8) = .empty;
        defer label_text.deinit(self.allocator);
        try self.appendSanitizedText(&label_text, base.label());
        try template.label.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(label_left) },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .pointer = .pointer,
        });
        try setDomRunText(template.label, label_text.items);

        if (subject_element) |value| {
            var description_text: std.ArrayList(u8) = .empty;
            defer description_text.deinit(self.allocator);
            try self.appendSanitizedText(&description_text, value.label());
            if (description_text.items.len > 0) {
                try template.description.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(label_left + ui.text.width(label_text.items) + 1) },
                    .top = .{ .cells = 0 },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                    .color = pending_foreground,
                });
                try setDomRunText(template.description, description_text.items);
            } else {
                try template.description.setStyle(.{ .display = .none });
            }
        } else {
            try template.description.setStyle(.{ .display = .none });
        }
    }

    /// Result labels are raw output text in places; the previous cell renderer
    /// skipped terminal control sequences and mapped control characters to a
    /// space. Do the same before handing the string to the DOM text run.
    fn appendSanitizedText(self: *OutputPeekTree, value: *std.ArrayList(u8), text: []const u8) !void {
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
    }
};

fn createDomRun(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText(""));
    _ = try parent.appendChild(span);
    return span;
}

fn setDomRunText(span: *ui.Node, text: []const u8) !void {
    if (span.firstChild()) |text_node| {
        try text_node.setTextContent(text);
    } else {
        try span.setTextContent(text);
    }
}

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

    var ui_window = try ui.Window.init(allocator, .{ .cols = 30, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var tree = try OutputPeekTree.init(allocator, &results);
    defer tree.deinit();
    try tree.refresh();
    tree.tree.setFocus(true);
    tree.select(tree.renderedItem(0).?);

    try tree.body.mount(parent);
    try tree.renderDom(ui.Rect.fromFloats(0, 0, 30, 6));
    try ui_window.paintFrame();

    const task_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(task_row);
    try std.testing.expectEqualStrings(" ▾ ▶ task", std.mem.trimEnd(u8, task_row, " "));
    const test_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(test_row);
    try std.testing.expectEqualStrings("     ✓ test", std.mem.trimEnd(u8, test_row, " "));

    // Focused selection paints the shared active-selection background.
    try std.testing.expectEqual(ui.cell.packColor(focused_selection_background), ui_window.grid().bg[ui_window.grid().index(0, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(row_background), ui_window.grid().bg[ui_window.grid().index(0, 1)]);

    // The row template is DOM under the shared row host: indent, twistie,
    // glyph, label, with a clickable label span.
    const content = treeContent(tree.body.element.?);
    try std.testing.expectEqual(@as(usize, 2), contentChildren(content));
    try std.testing.expectEqual(ui.Pointer.pointer, firstRowLabel(content).style().pointer.?);
    const held_row = content.firstChild().?;

    // Hover stays owned by the tree; the row repaints with the hover color and
    // `onHover` indent guides appear. Repainting reuses the row template.
    var hover = ui.MouseEvent{ .kind = .move, .x = 2, .y = 1 };
    try std.testing.expect(tree.tree.handleMouse(&hover));
    try tree.renderDom(ui.Rect.fromFloats(0, 0, 30, 6));
    try ui_window.paintFrame();
    try std.testing.expect(held_row == treeContent(tree.body.element.?).firstChild().?);
    try std.testing.expectEqual(ui.cell.packColor(hover_background), ui_window.grid().bg[ui_window.grid().index(0, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(1, 1)]);
    const hovered_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(hovered_row);
    try std.testing.expectEqualStrings(" │   ✓ test", std.mem.trimEnd(u8, hovered_row, " "));
    try std.testing.expectEqual(ui.Pointer.pointer, firstRowLabel(treeContent(tree.body.element.?)).style().pointer.?);
}

test "View: test results tree compresses a single message with its test row" {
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
    const message = try std.json.parseFromSliceLeaky(types.Value, a, "{\"type\":0,\"message\":\"failure detail\"}", .{});
    try run.appendMessages("task", "ctrl", &.{message});

    var ui_window = try ui.Window.init(allocator, .{ .cols = 34, .rows = 4 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var tree = try OutputPeekTree.init(allocator, &results);
    defer tree.deinit();
    try tree.refresh();
    try tree.body.mount(parent);
    try tree.renderDom(ui.Rect.fromFloats(0, 0, 34, 4));
    try ui_window.paintFrame();

    // The compressible result tree joins the test and its only message into
    // one rendered row, displaying the test label and the message description.
    try std.testing.expectEqual(@as(usize, 2), tree.tree.count());
    try std.testing.expectEqual(@as(usize, 2), contentChildren(treeContent(tree.body.element.?)));
    const row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("     ✓ test failure detail", std.mem.trimEnd(u8, row, " "));
}

/// `body root -> row host -> scroll view root -> viewport -> content`.
fn treeContent(root: *ui.Node) *ui.Node {
    return root.firstChild().?.firstChild().?.firstChild().?.firstChild().?;
}

fn firstRowLabel(content: *ui.Node) *ui.Node {
    return content.firstChild().?.firstChild().?.lastChild().?.prev.?;
}

fn contentChildren(node: *const ui.Node) usize {
    var count: usize = 0;
    var child = node.firstChild();
    while (child) |current| : (child = current.next) count += 1;
    return count;
}
