// Port of OutputPeekTree in
// src/vs/workbench/contrib/testing/browser/testResultsView/testResultsTree.ts.
// The shared ObjectTree retains identities and collapse state. Browser
// compression, context menus and coverage nodes are not yet ported.
const std = @import("std");
const ui = @import("ui");
const types = @import("../../common/testTypes.zig");
const Result = @import("../../common/testResult.zig").LiveTestResult;
const Results = @import("../../common/testResultService.zig").TestResultService;
const subject = @import("testResultsSubject.zig");
const Row = @import("../../../../../base/browser/ui/list/list.zig").Row;
const Allocator = std.mem.Allocator;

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
pub const OutputPeekTree = struct {
    allocator: Allocator,
    results: *Results,
    tree: *Tree,
    elements: std.StringHashMapUnmanaged(*Element) = .empty,

    pub fn init(a: Allocator, results: *Results) !OutputPeekTree {
        // The row renderer needs only its node, not the eventual owner address.
        const tree = try Tree.init(a, "testResultsTree", .{ .context = @constCast(&{}), .render = renderRow }, false, .{});
        return .{ .allocator = a, .results = results, .tree = tree };
    }

    pub fn deinit(self: *OutputPeekTree) void {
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

    fn renderRow(_: *anyopaque, row: *const Row, node: *const Tree.Model.Node) void {
        const item = node.element orelse return;
        const bg: ui.Color = if (row.selected) if (row.focused_selection) .{ .r = 4, .g = 57, .b = 94 } else .{ .r = 55, .g = 55, .b = 61 } else .{ .r = 30, .g = 30, .b = 33 };
        const style: ui.cell.PaintStyle = .{ .fg = ui.cell.packColor(.{ .r = 204, .g = 204, .b = 204 }), .bg = ui.cell.packColor(bg) };
        row.grid.fillRect(@floatFromInt(row.x), @floatFromInt(row.y), @floatFromInt(row.width), 1, style);
        const right = row.x + row.width;
        var x = @min(right, row.x + 1);
        for (0..node.depth -| 1) |_| {
            if (x >= right) break;
            if (row.render_indent_guides) row.grid.putCodepoint(x, row.y, '│', 1, style);
            x = @min(right, x + 2);
        }
        if (x >= right) return;
        if (node.collapsible) row.grid.putCodepoint(x, row.y, if (node.collapsed) '▸' else '▾', 1, style);
        x += 2;
        if (x >= right) return;
        const glyph: u21 = switch (item.state()) {
            .passed => '✓',
            .failed, .errored => '×',
            .running => '▶',
            .queued => '◷',
            .skipped => '−',
            .unset => if (item.kind == .task or item.kind == .run or item.kind == .older) ' ' else '○',
        };
        row.grid.putCodepoint(x, row.y, glyph, 1, style);
        x += 2;
        if (x < right) @import("testResultsOutput.zig").drawText(row.grid, x, row.y, right - x, item.label(), style);
    }
};
