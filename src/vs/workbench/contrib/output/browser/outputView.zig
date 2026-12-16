// Terminal adaptation of `src/vs/workbench/contrib/output/browser/outputView.ts`.
// Retains a single read-only, file-backed model and renders its visible lines
// as a DOM body. ViewBody owns the channel title, output lines and empty
// message, plus delegated wheel and link handlers. Text
// filtering is a terminal adaptation on Ctrl+F (comma-separated include terms,
// `!` exclusion); the filter widget, editor-backed selection/links and channel
// dropdown remain portable gaps. Left/right select adjacent channels, vertical
// keys scroll.
const std = @import("std");
const ui = @import("ui");
const dom_list = @import("../../../../base/browser/ui/list/listView.zig");
const output = @import("../../../services/output/common/output.zig");
const OutputService = @import("outputServices.zig").OutputService;
const QuickInputService = @import("../../../../platform/quickinput/browser/quickInputService.zig").QuickInputService;
const QuickItem = @import("../../../../platform/quickinput/common/quickInput.zig").Item;
const QuickPickItem = @import("../../../../platform/quickinput/common/quickInput.zig").QuickPickItem;
const views_mod = @import("../../../services/views/common/viewsService.zig");
const Layout = @import("../../../services/layout/browser/layoutService.zig");
const PaneCompositePart = @import("../../../browser/parts/paneCompositePart.zig");
const ThemeColors = @import("../../../browser/themeColors.zig").ThemeColors;
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;

pub const OutputViewPane = struct {
    pub const ID = output.OUTPUT_VIEW_ID;
    service: *OutputService,
    views: views_mod.IViewsService,
    pane: *PaneCompositePart.PaneCompositePart,
    layout: Layout.IWorkbenchLayoutService,
    host: struct {
        context: *anyopaque,
        changed: *const fn (*anyopaque) void,
        open_path: ?*const fn (*anyopaque, []const u8) void = null,
    },
    quick_input: ?*QuickInputService = null,
    /// When enabled new output keeps the bottom row visible; scrolling up
    /// turns it off until the view is returned to the bottom.
    auto_scroll: bool = true,
    scroll: usize = 0,
    page_rows: usize = 1,
    body: ViewBody = .{},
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
        self.body.deinit();
        self.service.setVisible(false);
    }

    fn onChanged(_: void, self: *OutputViewPane) !void {
        self.host.changed(self.host.context);
    }
    fn onActiveChanged(_: void, self: *OutputViewPane) !void {
        self.scroll = 0;
        self.auto_scroll = true;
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

    fn onKeyDown(ctx: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *OutputViewPane = @ptrCast(@alignCast(ctx.?));
        if (event.default_prevented) return;
        if (self.handleKey(event) catch false) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    pub fn handleKey(self: *OutputViewPane, event: *const ui.KeyEvent) !bool {
        if (event.key == .enter) {
            try self.pickChannel();
            return true;
        }
        if (event.key == .char and event.key.char == 'f' and event.mods.ctrl and !event.mods.alt) {
            try self.startFilter();
            return true;
        }
        if (event.key == .escape and self.service.filterText() != null) {
            try self.service.setFilterText("");
            self.scroll = 0;
            self.host.changed(self.host.context);
            return true;
        }
        switch (event.key) {
            .up => {
                self.scroll +|= 1;
                self.auto_scroll = false;
            },
            .down => {
                self.scroll -|= 1;
                if (self.scroll == 0) self.auto_scroll = true;
            },
            .page_up => {
                self.scroll +|= self.page_rows;
                self.auto_scroll = false;
            },
            .page_down => {
                self.scroll -|= self.page_rows;
                if (self.scroll == 0) self.auto_scroll = true;
            },
            .home => {
                self.scroll = std.math.maxInt(usize);
                self.auto_scroll = false;
            },
            .end => {
                self.scroll = 0;
                self.auto_scroll = true;
            },
            .left => try self.service.cycleChannels(true),
            .right => try self.service.cycleChannels(false),
            else => return false,
        }
        self.host.changed(self.host.context);
        return true;
    }

    const ChannelPick = struct {
        allocator: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        service: *OutputService,
        items: []const QuickPickItem,

        fn destroy(self: *ChannelPick) void {
            self.arena.deinit();
            self.allocator.destroy(self);
        }

        fn selected(context: *anyopaque, item: ?*const QuickItem) !void {
            const self: *ChannelPick = @ptrCast(@alignCast(context));
            defer self.destroy();
            const selected_item = item orelse return;
            _ = try self.service.showChannel(selected_item.id, true);
        }
    };

    fn pickChannel(self: *OutputViewPane) !void {
        const input = self.quick_input orelse return;
        if (self.service.channels.items.len == 0) return;
        const state = try self.service.allocator.create(ChannelPick);
        state.* = .{
            .allocator = self.service.allocator,
            .arena = .init(self.service.allocator),
            .service = self.service,
            .items = &.{},
        };
        errdefer state.destroy();
        const a = state.arena.allocator();
        const items = try a.alloc(QuickPickItem, self.service.channels.items.len);
        for (self.service.channels.items, items) |channel, *item| item.* = .{ .item = .{
            .id = try a.dupe(u8, channel.descriptor.id),
            .label = try a.dupe(u8, channel.descriptor.label),
        } };
        state.items = items;
        const active_id = if (self.service.active) |channel| channel.descriptor.id else null;
        try input.pick(items, .{ .placeholder = "Select an output channel", .active_id = active_id }, ChannelPick.selected, state);
    }

    fn startFilter(self: *OutputViewPane) !void {
        const input = self.quick_input orelse return;
        const placeholder = self.service.filterText() orelse "";
        try input.input(placeholder, filterAccepted, self);
    }

    fn filterAccepted(context: *anyopaque, value: ?[]const u8) !void {
        const self: *OutputViewPane = @ptrCast(@alignCast(context));
        try self.service.setFilterText(value orelse "");
        self.scroll = 0;
        self.host.changed(self.host.context);
    }

    pub fn mount(self: *OutputViewPane, parent: *ui.Node) !void {
        try self.body.mountWithListener(parent, .{
            .context = self,
            .key_down = onKeyDown,
            .mouse_down = onMouse,
            .wheel = onMouse,
        });
        try self.body.element.?.setAttribute("role", "document");
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *OutputViewPane = @ptrCast(@alignCast(context.?));
        if (event.kind == .wheel) {
            self.scrollBy(-@as(isize, event.delta_y));
        } else if (!self.handleMouse(event, event.current_target.?.boundingRect())) return;
        event.preventDefault();
        event.stopPropagation();
    }

    pub fn handleMouse(self: *OutputViewPane, event: *const ui.MouseEvent, content: ui.Rect) bool {
        if (event.kind != .down or event.button != .left) return false;
        const active = self.service.active orelse return false;
        const content_y = content.y.snap();
        if (event.y <= content_y) return false;
        const row = if (event.target == null) event.y - content_y - 1 else dom_list.getRowIndexFromEventTarget(event) orelse return false;
        const line_number = self.visibleLineNumber(active.model.content, row) orelse return false;
        const target = linkTarget(line_number) orelse return false;
        if (self.host.open_path) |open| open(self.host.context, target);
        return true;
    }

    fn visibleLineNumber(self: *OutputViewPane, text: []const u8, row: usize) ?[]const u8 {
        const filters: @import("outputServices.zig").OutputFilters = .{
            .text = self.service.filterText(),
            .trace = self.service.filter_trace,
            .debug = self.service.filter_debug,
            .info = self.service.filter_info,
            .warning = self.service.filter_warning,
            .error_level = self.service.filter_error,
        };
        var visible_count: usize = 0;
        var counter = std.mem.splitScalar(u8, text, '\n');
        while (counter.next()) |line| {
            if (@import("outputServices.zig").matchesOutputFilters(filters, std.mem.trimEnd(u8, line, "\r"))) visible_count += 1;
        }
        const max_scroll = visible_count -| self.page_rows;
        const scroll = @min(self.scroll, max_scroll);
        const first = max_scroll - scroll;
        var visible: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (!@import("outputServices.zig").matchesOutputFilters(filters, trimmed)) continue;
            if (visible < first) {
                visible += 1;
                continue;
            }
            if (visible - first == row) return trimmed;
            visible += 1;
        }
        return null;
    }

    pub fn scrollBy(self: *OutputViewPane, lines: isize) void {
        if (lines > 0) {
            self.scroll +|= @intCast(lines);
            self.auto_scroll = false;
        } else {
            self.scroll -|= @intCast(-lines);
            if (self.scroll == 0) self.auto_scroll = true;
        }
        self.host.changed(self.host.context);
    }

    pub fn toggleAutoScroll(self: *OutputViewPane) void {
        self.auto_scroll = !self.auto_scroll;
        if (self.auto_scroll) self.scroll = 0;
        self.host.changed(self.host.context);
    }

    pub fn render(self: *OutputViewPane, rect: ui.Rect, focused: bool, theme: ?*const ThemeColors) void {
        const x = rect.x.snap();
        const y = rect.y.snap();
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        const fg = if (theme) |p| p.colorOr("editor.foreground", .{ .r = 210, .g = 210, .b = 210 }) else ui.Color{ .r = 210, .g = 210, .b = 210 };
        const bg = if (theme) |p| p.colorOr("panel.background", .{ .r = 30, .g = 30, .b = 33 }) else ui.Color{ .r = 30, .g = 30, .b = 33 };
        self.renderDom(x, y, width, height, focused, fg, bg) catch |err|
            std.log.scoped(.output).warn("output view render failed: {s}", .{@errorName(err)});
    }

    /// Builds the channel title row and the visible output lines as DOM spans
    /// under the mounted view body.
    fn renderDom(
        self: *OutputViewPane,
        x: usize,
        y: usize,
        width: usize,
        height: usize,
        focused: bool,
        fg: ui.Color,
        bg: ui.Color,
    ) !void {
        const root = try self.body.layout(x, y, width, height, bg);
        if (self.auto_scroll) self.scroll = 0;
        const active = self.service.active;
        var title_buffer: [256]u8 = undefined;
        const title: ?[]const u8 = if (active) |channel| blk: {
            if (self.service.filterText()) |filter| {
                break :blk std.fmt.bufPrint(&title_buffer, "{s}  [filter: {s}]", .{ channel.descriptor.label, filter }) catch channel.descriptor.label;
            }
            break :blk channel.descriptor.label;
        } else null;
        try renderBodyDom(
            root,
            ui.Rect.fromFloats(0, 0, @floatFromInt(width), @floatFromInt(height)),
            title,
            if (active) |channel| channel.model.content else "",
            &self.scroll,
            &self.page_rows,
            focused,
            fg,
            .{
                .text = self.service.filterText(),
                .trace = self.service.filter_trace,
                .debug = self.service.filter_debug,
                .info = self.service.filter_info,
                .warning = self.service.filter_warning,
                .error_level = self.service.filter_error,
            },
        );
    }
};

/// Extracts the leading `path:line[:col]` or `path(line,col)` target from an
/// output line. Only path-shaped tokens are returned so ordinary log text
/// remains non-clickable.
pub fn linkTarget(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0) return null;
    const colon_start: usize = if (trimmed.len > 2 and std.ascii.isAlphabetic(trimmed[0]) and trimmed[1] == ':') 2 else 0;
    const colon = std.mem.indexOfScalarPos(u8, trimmed, colon_start, ':');
    const paren = std.mem.indexOfScalar(u8, trimmed, '(');
    const split = if (colon) |c| if (paren) |p| @min(c, p) else c else paren orelse return null;
    var candidate = std.mem.trim(u8, trimmed[0..split], " \t\"'`()[]");
    if (std.mem.lastIndexOfScalar(u8, candidate, ' ')) |space| candidate = candidate[space + 1 ..];
    if (candidate.len == 0) return null;
    if (std.mem.indexOfScalar(u8, candidate, '.') == null and std.mem.indexOfScalar(u8, candidate, '/') == null) return null;
    if (std.fs.path.isAbsolute(candidate) or std.mem.startsWith(u8, candidate, ".")) return candidate;
    return candidate;
}

/// Builds the output body under `doc`'s root: the channel title row (or the
/// no-channel message), then the visible lines selected by the existing
/// bottom-anchored `scroll` offset. `page_rows` is derived and clamped exactly
/// as the cell painter did.
fn renderBodyDom(
    root: *ui.Node,
    rect: ui.Rect,
    title: ?[]const u8,
    text: []const u8,
    scroll: *usize,
    page_rows: *usize,
    focused: bool,
    fg: ui.Color,
    filters: @import("outputServices.zig").OutputFilters,
) !void {
    const doc = root.ownerDocument();
    const left = rect.x.snap();
    const top = rect.y.snap();
    const width = rect.w.snap();
    const height = rect.h.snap();
    if (width == 0 or height == 0) return;
    var cursor = root.firstChild();
    const label = title orelse {
        _ = try reuseTextSpan(doc, root, &cursor, left, top, width, "No output channels", fg, false);
        hideAfter(cursor);
        return;
    };
    _ = try reuseTextSpan(doc, root, &cursor, left, top, width, label, fg, focused);
    if (height <= 1) {
        hideAfter(cursor);
        return;
    }
    page_rows.* = height - 1;
    var visible: usize = 0;
    var counter = std.mem.splitScalar(u8, text, '\n');
    while (counter.next()) |line| {
        if (@import("outputServices.zig").matchesOutputFilters(filters, std.mem.trimEnd(u8, line, "\r"))) visible += 1;
    }
    const max_scroll = visible -| page_rows.*;
    scroll.* = @min(scroll.*, max_scroll);
    const first = max_scroll - scroll.*;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var visible_index: usize = 0;
    var rendered: usize = 0;
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (!@import("outputServices.zig").matchesOutputFilters(filters, trimmed)) continue;
        if (visible_index < first) {
            visible_index += 1;
            continue;
        }
        if (rendered >= page_rows.*) break;
        const line_span = try reuseTextSpan(doc, root, &cursor, left, top + 1 + rendered, width, trimmed, fg, false);
        if (trimmed.len != 0 and width != 0) try dom_list.setRowIndex(line_span, rendered);
        rendered += 1;
        visible_index += 1;
    }
    hideAfter(cursor);
}

/// Reuses the next child span (or appends one when the visible row count
/// grows). The span keeps its identity and clips at `width` without an
/// ellipsis, matching the cell painter's hard truncation at the line width.
fn reuseTextSpan(
    doc: *ui.Document,
    parent: *ui.Node,
    cursor: *?*ui.Node,
    left: usize,
    top: usize,
    width: usize,
    value: []const u8,
    fg: ui.Color,
    bold: bool,
) !*ui.Node {
    const span = cursor.* orelse blk: {
        const created = try doc.createElement(.span);
        _ = try parent.appendChild(created);
        break :blk created;
    };
    cursor.* = span.nextSibling();
    try span.setStyle(.{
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
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(doc.allocator);
    const text = span.firstChild() orelse blk: {
        const created = try doc.createText("");
        _ = try span.appendChild(created);
        break :blk created;
    };
    try text.setTextContent(try visibleLine(doc.allocator, &buffer, value));
    try text.setStyle(.{ .color = fg, .bold = bold });
    return span;
}

fn hideAfter(cursor: ?*ui.Node) void {
    var node = cursor;
    while (node) |span| : (node = span.nextSibling()) span.setStyle(.{ .display = .none }) catch {};
}

/// Drops ASCII control bytes from a line before it becomes a DOM text run.
/// The cell painter skipped control characters without advancing a cell, so
/// they must not reach the text layout either. Lines without controls keep
/// their original slice.
fn visibleLine(allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), line: []const u8) ![]const u8 {
    for (line) |byte| {
        if (byte >= 0x20 and byte != 0x7f) continue;
        for (line) |value| {
            if (value < 0x20 or value == 0x7f) continue;
            try buffer.append(allocator, value);
        }
        return buffer.items;
    }
    return line;
}

test "View: output body builds the title, lines and no-channel message" {
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 20, .rows = 4 });
    defer surface.deinit();
    const doc = surface.document();
    const bg = ui.Color{ .r = 30, .g = 30, .b = 33 };
    const fg = ui.Color{ .r = 210, .g = 210, .b = 210 };
    const root = try doc.createElement(.div);
    try root.setStyle(.{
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
    try renderBodyDom(doc.root.?, ui.Rect.fromFloats(0, 0, 20, 4), "task", "one\ntwo\nthree\nfour", &scroll, &page_rows, true, fg, .{});
    try std.testing.expectEqual(@as(usize, 3), page_rows);
    // Bottom-anchored: scroll 0 shows the tail, so "two", "three" and "four".
    const title = root.firstChild().?;
    try std.testing.expectEqualStrings("task", title.firstChild().?.textData());
    try std.testing.expect(title.firstChild().?.paintStyle().?.bold orelse false);
    var child = title.nextSibling();
    var row: usize = 1;
    while (child) |span| : (child = span.nextSibling()) {
        const style = span.style();
        try std.testing.expectEqual(ui.Position.absolute, style.position.?);
        try std.testing.expectEqual(ui.WhiteSpace.pre, style.white_space.?);
        try std.testing.expectEqual(ui.Overflow.hidden, style.overflow.?);
        try std.testing.expectEqual(@as(f64, @floatFromInt(row)), style.top.?.cells);
        row += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), row);
    const first_line = title.nextSibling().?;
    try std.testing.expectEqualStrings("two", first_line.firstChild().?.textData());

    // Hit testing resolves the visible span at its row, not the root.
    try std.testing.expectEqual(title, (try surface.elementFromPoint(0, 0)).?);
    try std.testing.expectEqual(title.nextSibling().?, (try surface.elementFromPoint(0, 1)).?);

    // Scrolling up keeps the existing offset semantics: one line per unit.
    scroll = 1;
    try renderBodyDom(doc.root.?, ui.Rect.fromFloats(0, 0, 20, 4), "task", "one\ntwo\nthree\nfour", &scroll, &page_rows, false, fg, .{});
    try std.testing.expectEqualStrings("one", root.firstChild().?.nextSibling().?.firstChild().?.textData());
    try std.testing.expectEqual(title, root.firstChild().?);
    try std.testing.expectEqual(first_line, root.firstChild().?.nextSibling().?);

    // Without an active channel the body is the no-channel message only.
    try renderBodyDom(doc.root.?, ui.Rect.fromFloats(0, 0, 20, 4), null, "", &scroll, &page_rows, false, fg, .{});
    try std.testing.expect(root.firstChild() != null);
    try std.testing.expectEqual(title, root.firstChild().?);
    try std.testing.expectEqual(first_line, root.firstChild().?.nextSibling().?);
    try std.testing.expect(first_line.style().display == .none);
    try std.testing.expectEqualStrings("No output channels", root.firstChild().?.firstChild().?.textData());

    // Filtered rendering keeps only matching lines and clamps scrolling to the
    // filtered count.
    scroll = 0;
    try renderBodyDom(doc.root.?, ui.Rect.fromFloats(0, 0, 20, 4), "task", "one\ntwo\nthree\nfour", &scroll, &page_rows, false, fg, .{ .text = "two" });
    try std.testing.expectEqual(@as(usize, 3), page_rows);
    try std.testing.expectEqualStrings("two", root.firstChild().?.nextSibling().?.firstChild().?.textData());
    try std.testing.expectEqual(title, root.firstChild().?);
    try std.testing.expectEqual(first_line, root.firstChild().?.nextSibling().?);
    try std.testing.expect(first_line.style().display != .none);
}

test "View: mounted output link and wheel dispatch use the mounted row nodes" {
    const allocator = std.testing.allocator;
    const file_service = @import("../../../../platform/files/common/fileService.zig");
    const FileLoggerService = @import("../../../../platform/log/common/fileLog.zig").FileLoggerService;
    const Host = struct {
        opens: usize = 0,
        changes: usize = 0,
        last: ?[]const u8 = null,

        fn changed(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.changes += 1;
        }
        fn open(context: *anyopaque, path: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.opens += 1;
            self.last = path;
        }
    };

    var files = file_service.ProviderFileService.init(allocator);
    defer files.deinit();
    var loggers = FileLoggerService.init(allocator, std.testing.io, files.interface());
    defer loggers.deinit();
    var output_service = OutputService.init(allocator, files.interface(), &loggers);
    defer output_service.deinit();
    _ = try output_service.registerChannel(.{ .id = "links", .label = "Links" });
    try output_service.append("links", "first\nsecond\nthird\nfourth\nsrc/app.zig:3:4: error\n");

    var window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 5 });
    defer window.deinit();
    const root = try window.document().createElement(.div);
    window.document().setRoot(root);
    var host = Host{};
    var view = OutputViewPane{
        .service = &output_service,
        .views = undefined,
        .pane = undefined,
        .layout = undefined,
        .host = .{ .context = &host, .changed = Host.changed, .open_path = Host.open },
    };
    defer view.deinit();
    try view.mount(root);
    const rect = ui.Rect.fromFloats(0, 0, 40, 5);
    view.render(rect, true, null);
    try window.paintFrame();

    // The link line is the last visible row. Hit testing retargets its text
    // box to the nested line span, not the owning body container.
    const target = (try window.elementFromPoint(3, 3)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(target != view.body.element.?);
    try std.testing.expect(target.isElement() and target.tag() == .span);
    try std.testing.expect(std.mem.indexOf(u8, target.firstChild().?.textData(), "src/app.zig:3:4: error") != null);
    var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 3, .y = 3 };
    _ = try window.dispatchMouseAt(&click);
    try std.testing.expectEqual(@as(usize, 1), host.opens);
    try std.testing.expectEqualStrings("src/app.zig", host.last.?);
    try std.testing.expect(click.default_prevented);

    // One wheel event through the mounted listener scrolls one row and calls
    // the ownership callback once; it does not depend on a host-side scroll.
    const changes_before_wheel = host.changes;
    var wheel: ui.MouseEvent = .{ .kind = .wheel, .x = 3, .y = 2, .delta_y = -1 };
    _ = try window.dispatchMouseAt(&wheel);
    try std.testing.expectEqual(@as(usize, 1), view.scroll);
    try std.testing.expect(!view.auto_scroll);
    try std.testing.expectEqual(changes_before_wheel + 1, host.changes);
    try std.testing.expect(wheel.default_prevented);
    var wheel_again: ui.MouseEvent = .{ .kind = .wheel, .x = 3, .y = 2, .delta_y = -1 };
    _ = try window.dispatchMouseAt(&wheel_again);
    try std.testing.expectEqual(@as(usize, 2), view.scroll);
    try std.testing.expectEqual(changes_before_wheel + 2, host.changes);
}
