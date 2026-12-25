// Port of `src/vs/editor/contrib/suggest/browser/suggestWidgetDetails.ts`.
// The terminal overlay uses cell coordinates from the content widget's
// afterRender callback. ScrollView and the terminal Markdown DOM replace
// DomScrollableElement and the browser markdown renderer.
const std = @import("std");
const ui = @import("ui");
const browser = @import("../../../browser/editorBrowser.zig");
const completion = @import("../../../common/languages/completion.zig");
const markdown = @import("../../../common/markdown/markdownTerminalRenderer.zig");
const markdown_dom = @import("../../../common/markdown/markdownDomRenderer.zig");
const css = @import("media/suggest_css.zig");
const Widget = @import("suggestWidget.zig").SuggestWidget;

pub fn canExpandCompletionItem(value: ?*const completion.CompletionItem) bool {
    const item = value orelse return false;
    if (item.documentation) |docs| if (docs.len > 0) return true;
    const detail = item.detail orelse return false;
    return detail.len > 0 and (item.structured_label or !std.mem.eql(u8, detail, item.label));
}

pub fn stop(_: ?*anyopaque, event: *ui.MouseEvent) void {
    event.preventDefault();
    event.stopPropagation();
}

pub const SuggestDetailsWidget = struct {
    node: ?*ui.Node = null,
    scroll: ui.ScrollView = undefined,
    parsed: ?markdown.Content = null,
    focused: bool = false,
    loading: bool = false,
    scroll_top: usize = 0,

    fn clearContents(self: *SuggestDetailsWidget) void {
        if (self.parsed) |*parsed| parsed.deinit();
        self.parsed = null;
        self.loading = false;
        self.scroll_top = 0;
    }

    fn renderItem(self: *SuggestDetailsWidget, owner: *Widget, item: *const completion.CompletionItem) void {
        self.clearContents();
        if (self.node) |node| {
            node.clearTextSelection();
            node.clearChildren();
        }
        if (item.documentation_is_markdown) {
            if (item.documentation) |docs| self.parsed = markdown.parseWithOptions(owner.allocator, owner.host.io, docs, .{
                .text_color = owner.theme.foreground,
                .code_fence_fallback_language = "plaintext",
            }) catch null;
        }
    }

    fn rows(text: []const u8, cols: usize) usize {
        if (text.len == 0) return 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var count: usize = 0;
        while (lines.next()) |line| count += @max(1, std.math.divCeil(usize, ui.text.width(line), @max(1, cols)) catch 1);
        return count;
    }

    fn contentHeight(self: *const SuggestDetailsWidget, item: *const completion.CompletionItem, cols: usize) usize {
        if (self.loading) return 1;
        var count = rows(item.detail orelse "", cols -| 3);
        if (self.parsed) |parsed| {
            for (parsed.lines) |line| count += @max(1, std.math.divCeil(usize, line.width(), @max(1, cols -| 2)) catch 1);
        } else count += rows(item.documentation orelse "", cols -| 2);
        return @max(1, count);
    }

    fn onScroll(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *SuggestDetailsWidget = @ptrCast(@alignCast(context orelse return));
        self.scroll_top = top;
    }

    fn close(context: ?*anyopaque, event: *ui.MouseEvent) void {
        stop(null, event);
        const owner: *Widget = @ptrCast(@alignCast(context orelse return));
        owner.toggleDetails();
    }

    fn render(self: *SuggestDetailsWidget, parent: *ui.Node, owner: *Widget, cols: usize, height: usize) !void {
        const item = owner.model.selectedItem() orelse return;
        const root = try css.append(parent, .div, .suggest_details);
        self.node = root;
        root.setFocusable(true);
        const detail = if (self.loading) "Loading..." else item.detail orelse "";
        const docs = if (self.loading) "" else item.documentation orelse "";
        try css.set(root, .no_type, detail.len == 0);
        try css.set(root, .detail_and_doc, detail.len > 0 and docs.len > 0);
        try self.scroll.init(root.ownerDocument(), root, .{
            .width = cols,
            .height = height,
            .content_height = self.contentHeight(item, cols),
            .initial_scroll = self.scroll_top,
            .track_color = null,
            .thumb_color = owner.theme.scrollbar_foreground,
            .on_scroll = .{ .context = self, .callback = onScroll },
        });
        const body = self.scroll.contentNode();
        try body.addClass(css.Class.body);
        const header = try css.append(body, .div, .header);
        const button = try css.append(header, .span, .close);
        try button.setStyle(.{ .left = .{ .cells = @floatFromInt(self.scroll.viewportWidth() -| 2) } });
        const icon = @import("../../../../platform/theme/common/iconPresentation.zig").codicon(@import("../../../../base/common/codicons.zig").Codicon.close, "×");
        try button.setTextContent(if (owner.theme.icons) |icons| icons.resolveIcon(icon) else icon.fallback);
        try button.addEventListener(.{ .context = owner, .mouse_down = stop, .click = close });
        const type_node = try css.append(header, .p, .type_label);
        try css.set(type_node, .hidden, detail.len == 0);
        if (detail.len > 0) {
            try type_node.setTextContent(detail);
            try ui.text_selection.markRow(type_node);
        }
        const docs_node = try css.append(body, .p, .docs);
        if (self.parsed) |*parsed| {
            var mounted = try markdown_dom.renderContent(owner.allocator, root.ownerDocument(), docs_node, parsed, .{
                .foreground = owner.theme.foreground,
                .divider = markdown.rule_color,
                .code_background = null,
            });
            defer mounted.deinit();
            try mounted.root.addClass(css.Class.markdown_docs);
        } else if (docs.len > 0) {
            try docs_node.setTextContent(docs);
            try ui.text_selection.markRow(docs_node);
        } else try docs_node.addClass(css.Class.hidden);
        if (root.ownerDocument().defaultView()) |win| {
            win.ensureLayout() catch {};
            const measured = @max(@as(usize, 1), body.boundingRect().h.snap());
            self.scroll.setContentSize(self.scroll.viewportWidth(), measured);
        }
    }
};

pub const SuggestDetailsOverlay = struct {
    owner: *Widget,
    widget: SuggestDetailsWidget = .{},
    anchor: ?ui.Rect = null,
    visible: bool = false,
    cols: usize = 0,
    rows: usize = 0,
    side: enum { east, west, below, above } = .east,

    pub fn interface(self: *SuggestDetailsOverlay) browser.IOverlayWidget {
        return .{ .context = self, .get_id = id, .get_position = preference, .get_position_coordinates = coordinates, .allow_editor_overflow = true, .width = width, .height = height, .build = build, .update = update, .focus_node = focusNode, .is_focused = focused, .on_before_node_removed = removed };
    }

    pub fn show(self: *SuggestDetailsOverlay) void {
        const selected = self.owner.model.selectedItem();
        if (!canExpandCompletionItem(selected)) return self.hide();
        self.visible = true;
        self.widget.renderItem(self.owner, selected.?);
    }

    pub fn showLoading(self: *SuggestDetailsOverlay) void {
        self.visible = true;
        self.widget.clearContents();
        self.widget.loading = true;
        if (self.widget.node) |node| node.clearChildren();
    }

    pub fn hide(self: *SuggestDetailsOverlay) void {
        self.visible = false;
        self.widget.focused = false;
        if (self.widget.node) |node| node.clearTextSelection();
        self.widget.clearContents();
    }

    pub fn isVisible(self: *const SuggestDetailsOverlay) bool {
        return self.visible;
    }

    pub fn contains(self: *const SuggestDetailsOverlay, target: ?*ui.Node) bool {
        const root = self.widget.node orelse return false;
        var current = target;
        while (current) |node| : (current = node.parent) if (node == root) return true;
        return false;
    }

    pub fn placeAtAnchor(self: *SuggestDetailsOverlay, anchor: ?ui.Rect) void {
        self.anchor = anchor;
    }

    fn from(context: *anyopaque) *SuggestDetailsOverlay {
        return @ptrCast(@alignCast(context));
    }
    fn id(_: *anyopaque) []const u8 {
        return "editor.contrib.suggestWidgetDetails";
    }
    fn preference(_: *anyopaque) browser.OverlayWidgetPositionPreference {
        return .top_left_corner;
    }
    fn width(context: *anyopaque, cols: usize) usize {
        const self = from(context);
        const anchor = self.anchor orelse return 0;
        if (!self.visible) return 0;
        const selected = self.owner.model.selectedItem() orelse return 0;
        const east = cols -| (anchor.x.snap() + anchor.w.snap());
        const west = anchor.x.snap();
        const above = anchor.y.snap();
        const available = self.owner.host.text_height(self.owner.host.context);
        const below = available -| (above + anchor.h.snap());
        const desired = @min(40, cols);
        self.side = if (east >= desired) .east else if (west >= desired) .west else if (@max(east, west) >= 24 or @max(above, below) == 0) (if (east >= west) .east else .west) else if (below >= above) .below else .above;
        self.cols = switch (self.side) {
            .east => @min(desired, east),
            .west => @min(desired, west),
            .above, .below => @min(cols, anchor.w.snap()),
        };
        const max_rows = switch (self.side) {
            .above => above,
            .below => below,
            else => available,
        };
        self.rows = @min(max_rows, self.widget.contentHeight(selected, self.cols));
        return self.cols;
    }
    fn height(context: *anyopaque) usize {
        return from(context).rows;
    }
    fn coordinates(context: *anyopaque, cols: usize, editor_height: usize, w: usize, h: usize) ?browser.OverlayWidgetCoordinates {
        const self = from(context);
        const anchor = self.anchor orelse return null;
        const x = anchor.x.snap();
        const y = anchor.y.snap();
        return .{
            .left = @min(cols -| w, switch (self.side) {
                .east => x + anchor.w.snap(),
                .west => x -| w,
                else => x,
            }),
            .top = @min(editor_height -| h, switch (self.side) {
                .above => y -| h,
                .below => y + anchor.h.snap(),
                else => y,
            }),
        };
    }
    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const root = try doc.createElement(.div);
        try root.addClass(css.Class.suggest_details_container);
        _ = try update(context, doc, root);
        return root;
    }
    fn update(context: *anyopaque, _: *ui.Document, node: *ui.Node) !bool {
        const self = from(context);
        if (self.widget.node) |root| {
            if (root.firstChild() != null and self.widget.scroll.viewport_height == self.rows and
                self.widget.scroll.viewportWidth() == ui.ScrollView.contentWidth(self.cols, self.rows, self.widget.scroll.content_height)) return false;
        }
        self.widget.node = null;
        node.clearChildren();
        try self.widget.render(node, self.owner, self.cols, self.rows);
        return true;
    }
    fn focusNode(context: *anyopaque) ?*ui.Node {
        return from(context).widget.node;
    }
    fn focused(context: *anyopaque) bool {
        const self = from(context);
        return self.widget.focused or (if (self.widget.node) |node| node.hasTextSelection() else false);
    }
    fn removed(context: *anyopaque, _: bool) void {
        from(context).widget.node = null;
    }
};
