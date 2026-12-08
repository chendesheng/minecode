// Port of TestResultsView in testingOutputPeek.ts. The registered panel
// ViewPane owns its TestResultsViewContent; editor peek widgets are deferred.
const std = @import("std");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const ui = @import("ui");
const Pane = @import("../../../browser/parts/views/viewPaneContainer.zig").Pane;
const views = @import("../../../common/views.zig");
const Results = @import("../common/testResultService.zig").TestResultService;
const Content = @import("testResultsView/testResultsViewContent.zig").TestResultsViewContent;

pub const TestResultsView = struct {
    pub const ID = "workbench.panel.testResults.view";
    pub const container_id = "workbench.panel.testResults";
    content: *Content,

    pub fn create(a: std.mem.Allocator, results: *Results, host: Content.Host) !*TestResultsView {
        const self = try a.create(TestResultsView);
        errdefer a.destroy(self);
        self.* = .{ .content = try Content.create(a, results, host) };
        return self;
    }

    pub fn deinit(self: *TestResultsView) void {
        const allocator = self.content.allocator;
        self.content.deinit();
        allocator.destroy(self);
    }

    pub fn showLatestRun(self: *TestResultsView) !void {
        try self.content.showLatestRun();
    }

    pub fn pane(self: *TestResultsView) Pane {
        return .{ .id = ID, .title = "Test Results", .context = self, .mount = mountBody, .render_body = renderBody, .set_icon_presenter = setIconPresenter, .handle_key = handleKey, .handle_mouse = handleMouse, .set_focused = setFocused, .set_body_visible = setBodyVisible, .title_actions = titleActions };
    }

    fn setIconPresenter(context: *anyopaque, icons: ?icon_presentation.IIconPresenter) void {
        const self: *TestResultsView = @ptrCast(@alignCast(context));
        self.content.history.icons = icons;
    }

    fn mountBody(context: *anyopaque, parent: *ui.Node) !void {
        const self: *TestResultsView = @ptrCast(@alignCast(context));
        try self.content.body.mount(parent);
    }

    fn renderBody(context: *anyopaque, grid: *ui.CellGrid, rect: ui.Rect, _: bool) !void {
        const self: *TestResultsView = @ptrCast(@alignCast(context));
        try self.content.render(grid, rect);
    }
    fn setFocused(context: *anyopaque, focused: bool) void {
        const self: *TestResultsView = @ptrCast(@alignCast(context));
        self.content.setFocused(focused);
    }
    fn setBodyVisible(context: *anyopaque, visible: bool) void {
        const self: *TestResultsView = @ptrCast(@alignCast(context));
        self.content.setVisible(visible);
    }
    fn handleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
        const self: *TestResultsView = @ptrCast(@alignCast(context));
        return self.content.handleKey(event);
    }
    fn handleMouse(context: *anyopaque, event: *const ui.MouseEvent, _: ui.Rect) !bool {
        const self: *TestResultsView = @ptrCast(@alignCast(context));
        return self.content.handleMouse(event);
    }
    fn titleActions(_: *anyopaque) []const views.TitleAction {
        return &.{};
    }
};
