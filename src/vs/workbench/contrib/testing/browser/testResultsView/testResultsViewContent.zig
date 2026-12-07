// Port of TestResultsViewContent in testResultsViewContent.ts. The result
// history is a shared ObjectTree and the inspected subject is a separate
// content area. Terminal adaptation: the split divider and output pane are a
// `ui` DOM body blitted into the grid (`renderContentDom`); the history pane is
// the history tree's own DOM body. Scroll positions, focus and hit testing stay
// in this ported owner.
const std = @import("std");
const ui = @import("ui");
const results_mod = @import("../../common/testResultService.zig");
const tree_mod = @import("testResultsTree.zig");
const subject = @import("testResultsSubject.zig");
const output = @import("testResultsOutput.zig");
const dom_view_surface = @import("../../../../../base/browser/ui/domViewSurface.zig");
const Subscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const Allocator = std.mem.Allocator;

const output_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const divider_foreground = ui.Color{ .r = 62, .g = 62, .b = 66 };

pub const TestResultsViewContent = struct {
    allocator: Allocator,
    results: *results_mod.TestResultService,
    history: tree_mod.OutputPeekTree,
    current: ?subject.InspectSubject = null,
    display: std.heap.ArenaAllocator,
    text: []const u8 = "",
    scroll: usize = 0,
    visible: bool = false,
    tree_focused: bool = true,
    focused: bool = false,
    history_rect: ui.Rect = .{},
    output_rect: ui.Rect = .{},
    listener: ?Subscription = null,
    host: Host,
    /// Retained body surface for the output pane and the split divider.
    dom_body: ?dom_view_surface.BodySurface = null,

    pub const Host = struct { context: *anyopaque, changed: *const fn (*anyopaque) void };

    pub fn create(a: Allocator, results: *results_mod.TestResultService, host: Host) !*TestResultsViewContent {
        const self = try a.create(TestResultsViewContent);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .results = results, .history = try tree_mod.OutputPeekTree.init(a, results), .display = .init(a), .host = host };
        errdefer {
            self.history.deinit();
            self.display.deinit();
        }
        self.history.tree.view.setActivateHandler(self, activate);
        self.listener = try results.on_did_change.listenSignal(self, resultsChanged);
        return self;
    }

    pub fn deinit(self: *TestResultsViewContent) void {
        if (self.listener) |listener| listener.dispose();
        if (self.dom_body) |*body| body.deinit();
        self.history.deinit();
        self.display.deinit();
        self.allocator.destroy(self);
    }

    pub fn setVisible(self: *TestResultsViewContent, visible: bool) void {
        if (self.visible == visible) return;
        self.visible = visible;
        if (visible) self.resultsChanged() catch |err| std.log.scoped(.testing).warn("Test result view: {s}", .{@errorName(err)});
    }

    pub fn setFocused(self: *TestResultsViewContent, focused: bool) void {
        self.focused = focused;
        self.history.tree.setFocus(focused and self.tree_focused);
    }

    fn resultsChanged(self: *TestResultsViewContent) !void {
        if (!self.visible) return;
        try self.history.refresh();
        if (self.current == null) {
            try self.showLatestRun();
        } else {
            try self.refreshOutput();
        }
        self.host.changed(self.host.context);
    }

    pub fn showLatestRun(self: *TestResultsViewContent) !void {
        const element = self.history.firstTask() orelse return;
        self.history.select(element);
        try self.reveal(element.inspect().?);
    }

    pub fn reveal(self: *TestResultsViewContent, value: subject.InspectSubject) !void {
        self.current = value;
        self.scroll = 0;
        try self.refreshOutput();
        self.host.changed(self.host.context);
    }

    fn refreshOutput(self: *TestResultsViewContent) !void {
        _ = self.display.reset(.retain_capacity);
        self.text = "";
        if (self.current) |value| self.text = try value.output(self.display.allocator());
    }

    fn activate(context: ?*anyopaque, element: *tree_mod.Element) void {
        const self: *TestResultsViewContent = @ptrCast(@alignCast(context orelse return));
        if (element.inspect()) |value| {
            self.reveal(value) catch {};
        } else if (self.history.tree.isCollapsed(element)) {
            _ = self.history.tree.setCollapsed(element, false, false) catch false;
        }
    }

    fn bodySurface(self: *TestResultsViewContent) *dom_view_surface.BodySurface {
        if (self.dom_body == null) self.dom_body = dom_view_surface.BodySurface.init(self.allocator);
        return &self.dom_body.?;
    }

    pub fn render(self: *TestResultsViewContent, grid: *ui.CellGrid, rect: ui.Rect) !void {
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width < 3 or height == 0) return;
        // The upstream default is tree-right. A single cell separates the
        // subject from its history; no browser pixel/subpixel geometry.
        const history_width = @max(@as(usize, 1), width / 2);
        const output_width = width -| history_width -| 1;
        self.output_rect = .{ .x = rect.x, .y = rect.y, .w = @floatFromInt(output_width), .h = rect.h };
        self.history_rect = .{ .x = rect.x + @as(f64, @floatFromInt(output_width + 1)), .y = rect.y, .w = @floatFromInt(history_width), .h = rect.h };
        try self.renderContentDom(grid, rect, output_width, width, height);
        try self.history.renderDom(grid, self.history_rect);
    }

    /// Builds the output pane (through the converted output DOM renderer) and
    /// the split divider as DOM nodes. The output renderer appends absolute
    /// spans under the body root, so the pane starts at the body origin.
    fn renderContentDom(
        self: *TestResultsViewContent,
        grid: *ui.CellGrid,
        rect: ui.Rect,
        output_width: usize,
        width: usize,
        height: usize,
    ) !void {
        const body = self.bodySurface();
        const doc = try body.begin(width, height, output_background) orelse return;
        const root = doc.root.?;

        const title = if (self.current) |value| value.title() else "Test Output";
        try output.renderDom(doc, .{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(output_width),
            .h = @floatFromInt(height),
        }, title, self.text, &self.scroll, self.focused and !self.tree_focused);

        // The one-cell split divider between the subject and the history.
        for (0..height) |row| {
            const divider = try doc.createElement(.span);
            try divider.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(output_width) },
                .top = .{ .cells = @floatFromInt(row) },
                .width = .{ .cells = 1 },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .color = divider_foreground,
            });
            try divider.setTextContent("│");
            _ = try root.appendChild(divider);
        }

        try body.finish(grid, ui.cell.snap(rect.x), ui.cell.snap(rect.y), width, height);
    }

    pub fn handleKey(self: *TestResultsViewContent, event: *ui.KeyEvent) !bool {
        if (event.key == .tab or event.key == .backtab) {
            self.tree_focused = !self.tree_focused;
            self.history.tree.setFocus(self.focused and self.tree_focused);
            self.host.changed(self.host.context);
            return true;
        }
        if (self.tree_focused) {
            const consumed = self.history.tree.handleKey(event);
            if (consumed) self.host.changed(self.host.context);
            return consumed;
        }
        switch (event.key) {
            .up => self.scroll -|= 1,
            .down => self.scroll +|= 1,
            .page_up => self.scroll -|= ui.cell.snap(self.output_rect.h) -| 1,
            .page_down => self.scroll +|= ui.cell.snap(self.output_rect.h) -| 1,
            .home => self.scroll = 0,
            .end => self.scroll = std.math.maxInt(usize),
            else => return false,
        }
        self.host.changed(self.host.context);
        return true;
    }

    pub fn handleMouse(self: *TestResultsViewContent, event: *const ui.MouseEvent) bool {
        const in_history = event.x >= ui.cell.snap(self.history_rect.x);
        if (event.kind == .down and event.button == .left) {
            self.tree_focused = in_history;
            self.history.tree.setFocus(self.focused and self.tree_focused);
        }
        if (in_history) {
            const consumed = self.history.tree.handleMouse(event);
            if (consumed) self.host.changed(self.host.context);
            return consumed;
        }
        if (event.kind == .wheel) {
            if (event.delta_y > 0) self.scroll -|= @intCast(event.delta_y) else self.scroll +|= @intCast(-event.delta_y);
        }
        self.host.changed(self.host.context);
        return true;
    }
};

fn testHostChanged(_: *anyopaque) void {}

test "View: test results content paints output, divider and history DOM" {
    const allocator = std.testing.allocator;
    var results = results_mod.TestResultService.init(allocator, std.testing.io);
    defer results.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = try results.create("run", .null, false);
    const task = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"task\",\"name\":\"task\"}", .{});
    try run.addTask(task);
    const items = try std.json.parseFromSliceLeaky(std.json.Value, a, "[{\"extId\":\"ctrl\",\"label\":\"test\"}]", .{});
    try run.addTests("ctrl", items.array.items);
    try run.updateState("task", "ctrl", .passed, null);
    try run.appendOutput("task", "hello ✓\r\nworld\r\n\x1b[31mred\x1b[0m\r\n", .null, "ctrl");

    var changed: usize = 0;
    const content = try TestResultsViewContent.create(allocator, &results, .{
        .context = &changed,
        .changed = testHostChanged,
    });
    defer content.deinit();
    content.setVisible(true);
    content.setFocused(true);

    const rect = ui.Rect{ .x = 0, .y = 0, .w = 40, .h = 8 };
    var grid = try ui.CellGrid.init(allocator, 40, 8);
    defer grid.deinit();
    try content.render(&grid, rect);

    const title = try grid.rowText(allocator, 0);
    defer allocator.free(title);
    try std.testing.expect(std.mem.startsWith(u8, title, "task"));
    const first = try grid.rowText(allocator, 1);
    defer allocator.free(first);
    try std.testing.expect(std.mem.startsWith(u8, first, "hello ✓"));
    const second = try grid.rowText(allocator, 2);
    defer allocator.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second, "world"));
    const third = try grid.rowText(allocator, 3);
    defer allocator.free(third);
    try std.testing.expect(std.mem.startsWith(u8, third, "red"));

    // Split layout: 40 cells -> 19 output, divider at 19, 20 history cells.
    for (0..8) |row| try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(19, row)]);
    // The history pane starts at column 20; its tree row paints twistie at
    // 20+1, status glyph at 20+3 and the label at 20+5.
    try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(21, 0)]);
    try std.testing.expectEqual(@as(u32, '▶'), grid.cluster[grid.index(23, 0)]);
    try std.testing.expectEqual(@as(u32, 't'), grid.cluster[grid.index(25, 0)]);
    const history_row = try grid.rowText(allocator, 0);
    defer allocator.free(history_row);
    const divider_byte = std.mem.indexOf(u8, history_row, "│").?;
    try std.testing.expectEqualStrings(" ▾ ▶ task", std.mem.trimEnd(u8, history_row[divider_byte + "│".len ..], " "));

    // Focus: the title is bold only while the output pane owns focus.
    try std.testing.expect((grid.attrs[grid.index(0, 0)] & ui.cell.Attr.bold) == 0);
    var tab = ui.KeyEvent{ .key = .tab };
    try std.testing.expect(try content.handleKey(&tab));
    try content.render(&grid, rect);
    try std.testing.expect((grid.attrs[grid.index(0, 0)] & ui.cell.Attr.bold) != 0);

    // Pointer hover over the second history row repaints it and shows the
    // tree's `onHover` indent guide; the clickable label is a DOM node.
    var move = ui.MouseEvent{ .kind = .move, .x = 21, .y = 1 };
    try std.testing.expect(content.handleMouse(&move));
    try content.render(&grid, rect);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }), grid.bg[grid.index(20, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(21, 1)]);

    const content_root = content.dom_body.?.document().?.root.?;
    // Title, four output lines and one divider span per body row.
    try std.testing.expectEqual(@as(usize, 13), contentChildren(content_root));
    const history_content = content.history.dom_body.?.document().?.root.?.first_child.?.first_child.?.first_child.?;
    try std.testing.expectEqual(@as(usize, 2), contentChildren(history_content));
    try std.testing.expectEqual(ui.Pointer.pointer, history_content.first_child.?.lastChild().?.style().pointer.?);
}

fn contentChildren(node: *const ui.Node) usize {
    var count: usize = 0;
    var child = node.first_child;
    while (child) |current| : (child = current.next) count += 1;
    return count;
}
