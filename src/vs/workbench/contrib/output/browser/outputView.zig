// Terminal adaptation of `src/vs/workbench/contrib/output/browser/outputView.ts`.
// Retains a single read-only, file-backed model and renders its visible lines
// as a DOM body. The body surface is the shared `domViewSurface.BodySurface`
// helper: the channel title row, the output text lines and the no-channel
// message are absolutely positioned spans over the panel background. Filters,
// full editor-backed selection/link behavior and the channel dropdown remain
// portable gaps. Left/right select adjacent channels, vertical keys scroll.
const std = @import("std");
const ui = @import("ui");
const output = @import("../../../services/output/common/output.zig");
const OutputService = @import("outputServices.zig").OutputService;
const views_mod = @import("../../../services/views/common/viewsService.zig");
const Layout = @import("../../../services/layout/browser/layoutService.zig");
const PaneCompositePart = @import("../../../browser/parts/paneCompositePart.zig");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const domViewSurface = @import("../../../../base/browser/ui/domViewSurface.zig");

pub const OutputViewPane = struct {
    pub const ID = output.OUTPUT_VIEW_ID;
    service: *OutputService,
    views: views_mod.IViewsService,
    pane: *PaneCompositePart.PaneCompositePart,
    layout: Layout.IWorkbenchLayoutService,
    host: struct { context: *anyopaque, changed: *const fn (*anyopaque) void },
    scroll: usize = 0,
    page_rows: usize = 1,
    dom_body: ?domViewSurface.BodySurface = null,
    model_listener: ?usize = null,
    active_listener: ?usize = null,
    open_listener: ?usize = null,
    close_listener: ?usize = null,
    visibility_listener: ?usize = null,

    pub fn attach(self: *OutputViewPane) !void {
        self.model_listener = try self.service.on_did_change.listen(self, onChanged);
        self.active_listener = try self.service.on_active_output_channel.listen(self, onActiveChanged);
        self.open_listener = try self.pane.on_did_pane_composite_open.listen(self, onPanelOpened);
        self.close_listener = try self.pane.on_did_pane_composite_close.listen(self, onPanelClosed);
        self.visibility_listener = try self.layout.on_did_change_part_visibility.listen(self, onPartVisibilityChanged);
        self.updateVisibility();
    }

    pub fn deinit(self: *OutputViewPane) void {
        if (self.model_listener) |id| self.service.on_did_change.unlisten(id);
        if (self.active_listener) |id| self.service.on_active_output_channel.unlisten(id);
        if (self.open_listener) |id| self.pane.on_did_pane_composite_open.unlisten(id);
        if (self.close_listener) |id| self.pane.on_did_pane_composite_close.unlisten(id);
        if (self.visibility_listener) |id| self.layout.on_did_change_part_visibility.unlisten(id);
        if (self.dom_body) |*body| body.deinit();
        self.dom_body = null;
        self.service.setVisible(false);
    }

    fn onChanged(_: void, self: *OutputViewPane) !void {
        self.host.changed(self.host.context);
    }
    fn onActiveChanged(_: void, self: *OutputViewPane) !void {
        self.scroll = 0;
        self.host.changed(self.host.context);
    }
    fn onPanelOpened(_: PaneCompositePart.OpenEvent, self: *OutputViewPane) !void {
        self.updateVisibility();
    }
    fn onPanelClosed(_: []const u8, self: *OutputViewPane) !void {
        self.updateVisibility();
    }
    fn onPartVisibilityChanged(event: Layout.IPartVisibilityChangeEvent, self: *OutputViewPane) !void {
        if (event.part_id == .panel) self.updateVisibility();
    }
    fn updateVisibility(self: *OutputViewPane) void {
        self.service.setVisible(self.views.isViewVisible(ID));
    }

    fn bodySurface(self: *OutputViewPane) *domViewSurface.BodySurface {
        if (self.dom_body == null) self.dom_body = domViewSurface.BodySurface.init(self.service.allocator);
        return &self.dom_body.?;
    }

    pub fn handleKey(self: *OutputViewPane, event: *const ui.KeyEvent) !bool {
        switch (event.key) {
            .up => self.scroll +|= 1,
            .down => self.scroll -|= 1,
            .page_up => self.scroll +|= self.page_rows,
            .page_down => self.scroll -|= self.page_rows,
            .home => self.scroll = std.math.maxInt(usize),
            .end => self.scroll = 0,
            .left => try self.service.cycleChannels(true),
            .right => try self.service.cycleChannels(false),
            else => return false,
        }
        self.host.changed(self.host.context);
        return true;
    }

    pub fn scrollBy(self: *OutputViewPane, lines: isize) void {
        if (lines > 0) self.scroll +|= @intCast(lines) else self.scroll -|= @intCast(-lines);
        self.host.changed(self.host.context);
    }

    pub fn render(self: *OutputViewPane, grid: *ui.CellGrid, rect: ui.Rect, focused: bool, theme: ?*const ThemeColors) void {
        const x = ui.cell.snap(rect.x);
        const y = ui.cell.snap(rect.y);
        const width = ui.cell.snap(rect.w);
        const height = ui.cell.snap(rect.h);
        if (width == 0 or height == 0) return;
        const fg = if (theme) |p| p.colorOr("editor.foreground", .{ .r = 210, .g = 210, .b = 210 }) else ui.Color{ .r = 210, .g = 210, .b = 210 };
        const bg = if (theme) |p| p.colorOr("panel.background", .{ .r = 30, .g = 30, .b = 33 }) else ui.Color{ .r = 30, .g = 30, .b = 33 };
        self.renderDom(grid, x, y, width, height, focused, fg, bg) catch |err|
            std.log.scoped(.output).warn("output view render failed: {s}", .{@errorName(err)});
    }

    /// Builds the channel title row and the visible output lines as DOM spans
    /// under the body surface and blits the painted surface into `grid`.
    fn renderDom(
        self: *OutputViewPane,
        grid: *ui.CellGrid,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        fg: ui.Color,
        bg: ui.Color,
    ) !void {
        const body = self.bodySurface();
        const doc = (try body.begin(width, height, bg)) orelse return;
        const active = self.service.active;
        try renderBodyDom(
            doc,
            .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .w = @floatFromInt(width), .h = @floatFromInt(height) },
            if (active) |channel| channel.descriptor.label else null,
            if (active) |channel| channel.model.content else "",
            &self.scroll,
            &self.page_rows,
            focused,
            fg,
        );
        try body.finish(grid, x, y, width, height);
    }
};

/// Builds the output body under `doc`'s root: the channel title row (or the
/// no-channel message), then the visible lines selected by the existing
/// bottom-anchored `scroll` offset. `page_rows` is derived and clamped exactly
/// as the cell painter did.
fn renderBodyDom(
    doc: *ui.Document,
    rect: ui.Rect,
    title: ?[]const u8,
    text: []const u8,
    scroll: *usize,
    page_rows: *usize,
    focused: bool,
    fg: ui.Color,
) !void {
    const root = doc.root orelse return;
    const left = ui.cell.snap(rect.x);
    const top = ui.cell.snap(rect.y);
    const width = ui.cell.snap(rect.w);
    const height = ui.cell.snap(rect.h);
    if (width == 0 or height == 0) return;
    const label = title orelse {
        try appendTextSpan(doc, root, left, top, width, "No output channels", fg, false);
        return;
    };
    try appendTextSpan(doc, root, left, top, width, label, fg, focused);
    if (height <= 1) return;
    page_rows.* = height - 1;
    const count = std.mem.count(u8, text, "\n") + 1;
    const max_scroll = count -| page_rows.*;
    scroll.* = @min(scroll.*, max_scroll);
    const first = max_scroll - scroll.*;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var index: usize = 0;
    while (lines.next()) |line| : (index += 1) {
        if (index < first) continue;
        const row = index - first;
        if (row >= page_rows.*) break;
        try appendTextSpan(doc, root, left, top + 1 + row, width, std.mem.trimEnd(u8, line, "\r"), fg, false);
    }
}

/// Appends one absolutely positioned, single-cell-high text span. The span
/// clips at `width` without an ellipsis, matching the cell painter's hard
/// truncation at the line width.
fn appendTextSpan(doc: *ui.Document, parent: *ui.Node, left: usize, top: usize, width: usize, value: []const u8, fg: ui.Color, bold: bool) !void {
    if (width == 0) return;
    const span = try doc.createElement(.span);
    span.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = @floatFromInt(top) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        // `pre` preserves the leading indentation the cell painter wrote and,
        // like `nowrap`, never wraps; `nowrap` would collapse and trim spaces.
        .white_space = .pre,
        .overflow = .hidden,
    });
    const text = try doc.createText(try visibleLine(doc, value));
    text.setStyle(.{ .color = fg, .bold = bold });
    _ = try span.appendChild(text);
    _ = try parent.appendChild(span);
}

/// Drops ASCII control bytes from a line before it becomes a DOM text run.
/// The cell painter skipped control characters without advancing a cell, so
/// they must not reach the text layout either. Lines without controls keep
/// their original slice.
fn visibleLine(doc: *ui.Document, line: []const u8) ![]const u8 {
    for (line) |byte| {
        if (byte >= 0x20 and byte != 0x7f) continue;
        var buffer: std.ArrayList(u8) = .empty;
        for (line) |value| {
            if (value < 0x20 or value == 0x7f) continue;
            try buffer.append(doc.arena.allocator(), value);
        }
        return buffer.items;
    }
    return line;
}

test "View: output body builds the title, lines and no-channel message" {
    const allocator = std.testing.allocator;
    var surface = try ui.Surface.init(allocator, .{ .cols = 20, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const bg = ui.Color{ .r = 30, .g = 30, .b = 33 };
    const fg = ui.Color{ .r = 210, .g = 210, .b = 210 };
    const root = try doc.createElement(.div);
    root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 4 },
        .background = bg,
    });
    doc.setRoot(root);

    var scroll: usize = 0;
    var page_rows: usize = 0;
    try renderBodyDom(doc, .{ .x = 0, .y = 0, .w = 20, .h = 4 }, "task", "one\ntwo\nthree\nfour", &scroll, &page_rows, true, fg);
    try std.testing.expectEqual(@as(usize, 3), page_rows);
    // Bottom-anchored: scroll 0 shows the tail, so "two", "three" and "four".
    const title = root.firstChild().?;
    try std.testing.expectEqualStrings("task", title.firstChild().?.asText().data);
    try std.testing.expect(title.firstChild().?.paintStyle().?.bold orelse false);
    var child = title.nextSibling();
    var row: usize = 1;
    while (child) |span| : (child = span.nextSibling()) {
        const style = span.asElement().style;
        try std.testing.expectEqual(ui.Position.absolute, style.position.?);
        try std.testing.expectEqual(ui.WhiteSpace.pre, style.white_space.?);
        try std.testing.expectEqual(ui.Overflow.hidden, style.overflow.?);
        try std.testing.expectEqual(@as(f64, @floatFromInt(row)), style.top.?.cells);
        row += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), row);
    try std.testing.expectEqualStrings("two", title.nextSibling().?.firstChild().?.asText().data);

    // Hit testing resolves the visible span at its row, not the root.
    try std.testing.expectEqual(title, (try surface.elementFromPoint(0, 0)).?);
    try std.testing.expectEqual(title.nextSibling().?, (try surface.elementFromPoint(0, 1)).?);

    // Scrolling up keeps the existing offset semantics: one line per unit.
    scroll = 1;
    doc.destroyChildren(root);
    try renderBodyDom(doc, .{ .x = 0, .y = 0, .w = 20, .h = 4 }, "task", "one\ntwo\nthree\nfour", &scroll, &page_rows, false, fg);
    try std.testing.expectEqualStrings("one", root.firstChild().?.nextSibling().?.firstChild().?.asText().data);

    // Without an active channel the body is the no-channel message only.
    doc.destroyChildren(root);
    try renderBodyDom(doc, .{ .x = 0, .y = 0, .w = 20, .h = 4 }, null, "", &scroll, &page_rows, false, fg);
    try std.testing.expect(root.firstChild() != null);
    try std.testing.expect(root.firstChild().?.nextSibling() == null);
    try std.testing.expectEqualStrings("No output channels", root.firstChild().?.firstChild().?.asText().data);
}
