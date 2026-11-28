// Port of TestResultsViewContent in testResultsViewContent.ts. The result
// history is a shared ObjectTree and the inspected subject is a separate
// content area. Terminal row/cell layout replaces browser split/stack widgets.
const std = @import("std");
const ui = @import("ui");
const results_mod = @import("../../common/testResultService.zig");
const tree_mod = @import("testResultsTree.zig");
const subject = @import("testResultsSubject.zig");
const output = @import("testResultsOutput.zig");
const Subscription = @import("../../../../../base/common/event.zig").SignalSubscription;
const Allocator = std.mem.Allocator;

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

    pub fn render(self: *TestResultsViewContent, grid: *ui.CellGrid, rect: ui.Rect) void {
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width < 3 or height == 0) return;
        // The upstream default is tree-right. A single cell separates the
        // subject from its history; no browser pixel/subpixel geometry.
        const history_width = @max(@as(usize, 1), width / 2);
        const output_width = width -| history_width -| 1;
        self.output_rect = .{ .x = rect.x, .y = rect.y, .w = @floatFromInt(output_width), .h = rect.h };
        self.history_rect = .{ .x = rect.x + @as(f64, @floatFromInt(output_width + 1)), .y = rect.y, .w = @floatFromInt(history_width), .h = rect.h };
        const title = if (self.current) |value| value.title() else "Test Output";
        output.render(grid, self.output_rect, title, self.text, &self.scroll, self.focused and !self.tree_focused);
        self.history.tree.render(grid, self.history_rect);
        const style: ui.cell.PaintStyle = .{ .fg = ui.cell.packColor(.{ .r = 62, .g = 62, .b = 66 }), .bg = ui.cell.packColor(.{ .r = 30, .g = 30, .b = 33 }) };
        for (0..height) |row| grid.putCodepoint(ui.cell.snap(rect.x) + output_width, ui.cell.snap(rect.y) + row, '│', 1, style);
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
