// Port of TestResultsViewContent in testResultsViewContent.ts. The result
// history is a shared CompressibleObjectTree and the inspected subject is a separate
// content area. Terminal adaptation: the split divider and output pane are
// retained `ui` DOM nodes mounted in the body (`renderContentDom`); the
// history pane is the history tree's own DOM body, with rows hosted through
// the shared tree row host. Scroll positions, focus and hit testing stay in
// this ported owner.
const std = @import("std");
const ui = @import("ui");
const results_mod = @import("../../common/testResultService.zig");
const tree_mod = @import("testResultsTree.zig");
const subject = @import("testResultsSubject.zig");
const output = @import("testResultsOutput.zig");
const ViewBody = @import("../../../../../base/browser/ui/viewBody.zig").ViewBody;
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
    body: ViewBody = .{},
    output_host: ?*ui.Node = null,
    divider_host: ?*ui.Node = null,
    divider_rows: std.ArrayList(*ui.Node) = .empty,

    pub const Host = struct { context: *anyopaque, changed: *const fn (*anyopaque) void };

    pub fn create(a: Allocator, results: *results_mod.TestResultService, host: Host) !*TestResultsViewContent {
        const self = try a.create(TestResultsViewContent);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .results = results, .history = try tree_mod.OutputPeekTree.init(a, results), .display = .init(a), .host = host };
        errdefer {
            self.history.deinit();
            self.display.deinit();
        }
        self.history.tree.setActivateHandler(self, activate);
        self.listener = try results.on_did_change.listenSignal(self, resultsChanged);
        return self;
    }

    pub fn deinit(self: *TestResultsViewContent) void {
        if (self.listener) |listener| listener.dispose();
        self.divider_rows.deinit(self.allocator);
        self.body.deinit();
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

    pub fn render(self: *TestResultsViewContent, rect: ui.Rect) !void {
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width < 3 or height == 0) return;
        // The upstream default is tree-right. A single cell separates the
        // subject from its history; no browser pixel/subpixel geometry.
        const history_width = @max(@as(usize, 1), width / 2);
        const output_width = width -| history_width -| 1;
        self.output_rect = ui.Rect.fromFloats(rect.floatX(), rect.floatY(), @floatFromInt(output_width), rect.floatH());
        self.history_rect = ui.Rect.fromFloats(rect.floatX() + @as(f64, @floatFromInt(output_width + 1)), rect.floatY(), @floatFromInt(history_width), rect.floatH());
        try self.renderContentDom(rect, output_width, width, height);
        try self.history.body.mount(self.body.element.?);
        try self.history.renderDom(self.history_rect);
    }

    /// Builds the output pane (through the converted output DOM renderer) and
    /// the split divider as retained DOM nodes. Re-rendering updates these
    /// pane hosts in place so the history tree and its row templates survive.
    fn renderContentDom(
        self: *TestResultsViewContent,
        rect: ui.Rect,
        output_width: usize,
        width: usize,
        height: usize,
    ) !void {
        const root = try self.body.layout(rect.x.snap(), rect.y.snap(), width, height, output_background);
        const doc = root.ownerDocument();
        if (self.output_host == null) {
            const output_host = try doc.createElement(.div);
            _ = try root.appendChild(output_host);
            self.output_host = output_host;
        }
        if (self.divider_host == null) {
            const divider_host = try doc.createElement(.div);
            _ = try root.appendChild(divider_host);
            self.divider_host = divider_host;
        }

        const output_host = self.output_host.?;
        try output_host.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(output_width) },
            .height = .{ .cells = @floatFromInt(height) },
            .overflow = .hidden,
        });
        const title = if (self.current) |value| value.title() else "Test Output";
        try output.renderDom(output_host, ui.Rect.fromFloats(0, 0, @floatFromInt(output_width), @floatFromInt(height)), title, self.text, &self.scroll, self.focused and !self.tree_focused);

        // The one-cell split divider between the subject and the history.
        const divider_host = self.divider_host.?;
        try divider_host.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(output_width) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = @floatFromInt(height) },
            .overflow = .hidden,
        });
        while (self.divider_rows.items.len < height) {
            const row = try doc.createElement(.span);
            _ = try row.appendChild(try doc.createText("│"));
            _ = try divider_host.appendChild(row);
            try self.divider_rows.append(self.allocator, row);
        }
        for (self.divider_rows.items, 0..) |divider, row| {
            if (row < height) {
                try divider.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = @floatFromInt(row) },
                    .width = .{ .cells = 1 },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .overflow = .hidden,
                    .color = divider_foreground,
                });
            } else {
                try divider.setStyle(.{ .display = .none });
            }
        }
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
            .page_up => self.scroll -|= self.output_rect.h.snap() -| 1,
            .page_down => self.scroll +|= self.output_rect.h.snap() -| 1,
            .home => self.scroll = 0,
            .end => self.scroll = std.math.maxInt(usize),
            else => return false,
        }
        self.host.changed(self.host.context);
        return true;
    }

    pub fn handleMouse(self: *TestResultsViewContent, event: *const ui.MouseEvent) bool {
        const in_history = event.x >= self.history_rect.x.snap();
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
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 8 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    const content = try TestResultsViewContent.create(allocator, &results, .{
        .context = &changed,
        .changed = testHostChanged,
    });
    defer content.deinit();
    content.setVisible(true);
    content.setFocused(true);

    const rect = ui.Rect.fromFloats(0, 0, 40, 8);
    try content.body.mount(parent);
    try content.render(rect);
    try ui_window.paintFrame();

    const title = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(title);
    try std.testing.expect(std.mem.startsWith(u8, title, "task"));
    const first = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(first);
    try std.testing.expect(std.mem.startsWith(u8, first, "hello ✓"));
    const second = try ui_window.grid().rowText(allocator, 2);
    defer allocator.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second, "world"));
    const third = try ui_window.grid().rowText(allocator, 3);
    defer allocator.free(third);
    try std.testing.expect(std.mem.startsWith(u8, third, "red"));
    const retained_title = content.body.element.?.firstChild().?.firstChild().?;

    // Split layout: 40 cells -> 19 output, divider at 19, 20 history cells.
    for (0..8) |row| try std.testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(19, row)]);
    // The history pane starts at column 20; its tree row paints twistie at
    // 20+1, status glyph at 20+3 and the label at 20+5.
    try std.testing.expectEqual(@as(u32, '▾'), ui_window.grid().cluster[ui_window.grid().index(21, 0)]);
    try std.testing.expectEqual(@as(u32, '▶'), ui_window.grid().cluster[ui_window.grid().index(23, 0)]);
    try std.testing.expectEqual(@as(u32, 't'), ui_window.grid().cluster[ui_window.grid().index(25, 0)]);
    const history_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(history_row);
    const divider_byte = std.mem.indexOf(u8, history_row, "│").?;
    try std.testing.expectEqualStrings(" ▾ ▶ task", std.mem.trimEnd(u8, history_row[divider_byte + "│".len ..], " "));

    // Focus: the title is bold only while the output pane owns focus.
    try std.testing.expect((ui_window.grid().attrs[ui_window.grid().index(0, 0)] & ui.cell.Attr.bold) == 0);
    var tab = ui.KeyEvent{ .key = .tab };
    try std.testing.expect(try content.handleKey(&tab));
    try content.render(rect);
    try ui_window.paintFrame();
    try std.testing.expect((ui_window.grid().attrs[ui_window.grid().index(0, 0)] & ui.cell.Attr.bold) != 0);
    try std.testing.expect(retained_title == content.body.element.?.firstChild().?.firstChild().?);

    // Pointer hover over the second history row repaints it and shows the
    // tree's `onHover` indent guide; the clickable label is a DOM node.
    var move = ui.MouseEvent{ .kind = .move, .x = 21, .y = 1 };
    try std.testing.expect(content.handleMouse(&move));
    try content.render(rect);
    try ui_window.paintFrame();
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 42, .g = 45, .b = 46 }), ui_window.grid().bg[ui_window.grid().index(20, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(21, 1)]);

    const content_root = content.body.element.?;
    // Retained pane hosts: output pane, divider pane and history body.
    try std.testing.expectEqual(@as(usize, 3), contentChildren(content_root));
    const output_host = content_root.firstChild().?;
    const divider_host = output_host.next.?;
    try std.testing.expectEqual(@as(usize, 5), contentChildren(output_host));
    try std.testing.expectEqual(@as(usize, 8), contentChildren(divider_host));
    const history_content = content.history.body.element.?.firstChild().?.firstChild().?.firstChild().?.firstChild().?;
    try std.testing.expectEqual(@as(usize, 2), contentChildren(history_content));
    try std.testing.expectEqual(ui.Pointer.pointer, history_content.firstChild().?.firstChild().?.lastChild().?.prev.?.style().pointer.?);
}

test "View: test results content skips rendering below the minimum split width" {
    const allocator = std.testing.allocator;
    var results = results_mod.TestResultService.init(allocator, std.testing.io);
    defer results.deinit();
    var ui_window = try ui.Window.init(allocator, .{ .cols = 2, .rows = 4 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var changed: usize = 0;
    const content = try TestResultsViewContent.create(allocator, &results, .{
        .context = &changed,
        .changed = testHostChanged,
    });
    defer content.deinit();
    content.setVisible(true);
    content.setFocused(true);
    try content.body.mount(parent);
    try content.render(ui.Rect.fromFloats(0, 0, 2, 4));
    try ui_window.paintFrame();
    try std.testing.expect(content.body.element.?.firstChild() == null);
    try content.render(ui.Rect.fromFloats(0, 0, 20, 4));
    try ui_window.paintFrame();
    try std.testing.expect(content.body.element.?.firstChild() != null);
}

fn contentChildren(node: *const ui.Node) usize {
    var count: usize = 0;
    var child = node.firstChild();
    while (child) |current| : (child = current.next) count += 1;
    return count;
}
