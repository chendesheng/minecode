// Port of `src/vs/editor/contrib/hover/browser/contentHoverWidget.ts`.
//
// Terminal adaptation: the hover is a rounded box anchored to the model
// position computed by `RenderedContentHover`. Upstream is a resizable content
// widget with a sash, rounded border and pixel layout; terminal cells have no
// resize handles, so the box auto-sizes to its contents and clamps to the text
// area. Scrolling is line-based (there is no horizontal scrolling because the
// terminal renderer wraps the contents). The body is a `ui.ScrollView`: the UI
// library owns the scrollbar column and `fitWidth` decides whether the box can
// grow or must narrow its content, so this widget never computes a bar width.
//
// Browser-only pieces that are intentionally absent, documented in
// `README.md` and `docs/terminal-ui.md`:
//  * sash resizing and the `ResizableContentWidget` minimum/maximum geometry,
//  * the accessible-view hint and screen-reader announcements.
const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const std = @import("std");
const Allocator = std.mem.Allocator;

const ui = @import("ui");

const Position = @import("../../../common/core/position.zig").Position;
const editorBrowser = @import("../../../browser/editorBrowser.zig");
const HoverVerbosityAction = @import("hoverTypes.zig").HoverVerbosityAction;
const RenderedContentHover = @import("./contentHoverRendered.zig").RenderedContentHover;

const hover_css = @import("hover_css.zig");
const base_hover = @import("../../../../base/browser/ui/hover/hoverWidget.zig");
pub const Theme = base_hover.Theme;

/// Upstream `ContentHoverWidget.ID`.
pub const widget_id = "editor.contrib.resizableContentHoverWidget";

const border_width: usize = 1;
const min_width_cells: usize = 20;
const min_height_cells: usize = 3;

/// The view/editor facts the widget needs. The controller also owns hiding, so
/// `hide`/`focus_editor` go back to the controller instead of the editor.
pub const ContentHoverWidgetHost = struct {
    context: *anyopaque,
    text_height: *const fn (context: *anyopaque) usize,
    visible_row_of: *const fn (context: *anyopaque, position: Position) ?usize,
    request_frame: *const fn (context: *anyopaque) void,
    hide: *const fn (context: *anyopaque) void,
    focus_editor: *const fn (context: *anyopaque) void,
    state_changed: ?*const fn (context: *anyopaque, visible: bool, focused: bool) void = null,
    update_verbosity: ?*const fn (*anyopaque, HoverVerbosityAction, usize, bool) void = null,
};

pub const ContentHoverWidget = struct {
    allocator: Allocator,
    host: ContentHoverWidgetHost,
    theme: Theme = .{},
    clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService = null,
    /// Owned by the widget; replaced on every `show`.
    rendered: ?*RenderedContentHover = null,
    scroll_top: usize = 0,
    focused: bool = false,
    focused_part: ?usize = null,
    focused_action: ?HoverVerbosityAction = null,
    focused_copy: bool = false,
    focused_status_action: ?usize = null,
    focused_marker_link: ?usize = null,
    focused_markdown_link: ?usize = null,
    root: ?*ui.Node = null,
    scroll_view: ui.ScrollView = undefined,

    last_cols: usize = 0,
    widget_width: usize = 0,
    widget_height: usize = 0,
    content_width: usize = 0,
    content_rows: usize = 0,
    visible_rows: usize = 0,
    show_scrollbar: bool = false,
    preference: editorBrowser.ContentWidgetPositionPreference = .below,
    prefer_above: bool = true,
    /// Minimum content size requested by participants through the hover
    /// context (`setMinimumDimensions` upstream).
    minimum_width: usize = 1,
    minimum_height: usize = 1,

    pub fn init(allocator: Allocator, host: ContentHoverWidgetHost) !*ContentHoverWidget {
        const self = try allocator.create(ContentHoverWidget);
        self.* = .{
            .allocator = allocator,
            .host = host,
        };
        return self;
    }

    pub fn setClipboard(self: *ContentHoverWidget, clipboard: ?@import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService) void {
        self.clipboard = clipboard;
    }

    pub fn setTheme(self: *ContentHoverWidget, theme: Theme) void {
        self.theme = theme;
        if (self.rendered) |rendered| rendered.status_bar.setTheme(theme);
    }

    pub fn deinit(self: *ContentHoverWidget) void {
        self.clearRendered();
        self.allocator.destroy(self);
    }

    pub fn interface(self: *ContentHoverWidget) editorBrowser.IContentWidget {
        return .{
            .context = self,
            .get_id = getId,
            .get_position = getPosition,
            .width = width,
            .height = height,
            .build = build,
            .update = updateContent,
            .focus_node = focusNode,
            .is_focused = isFocusedCallback,
            .on_before_node_removed = beforeNodeRemoved,
        };
    }

    pub fn show(self: *ContentHoverWidget, rendered: *RenderedContentHover) void {
        // Keep focus when a new result replaces the contents of a focused
        // hover; the view re-focuses the rebuilt box.
        const was_focused = self.focused;
        const previous_part = self.focused_part;
        const previous_action = self.focused_action;
        const previous_copy = self.focused_copy;
        const previous_status_action = self.focused_status_action;
        const previous_marker_link = self.focused_marker_link;
        const previous_markdown_link = self.focused_markdown_link;
        self.clearRendered();
        self.rendered = rendered;
        rendered.status_bar.setTheme(self.theme);
        self.scroll_top = 0;
        self.focused = was_focused;
        if (previous_part != null and previous_part.? < rendered.parts.len) {
            self.focused_part = previous_part;
            self.focused_action = previous_action;
            self.focused_copy = previous_copy;
            self.focused_marker_link = previous_marker_link;
            self.focused_markdown_link = previous_markdown_link;
        }
        self.focused_status_action = previous_status_action;
        self.minimum_width = 1;
        self.minimum_height = 1;
        self.publishState();
        self.host.request_frame(self.host.context);
    }

    pub fn setMinimumDimensions(self: *ContentHoverWidget, minimum_width: usize, minimum_height: usize) void {
        self.minimum_width = @max(self.minimum_width, minimum_width);
        self.minimum_height = @max(self.minimum_height, minimum_height);
        self.host.request_frame(self.host.context);
    }

    /// Focuses the box; the view re-focuses `focus_node` after each rebuild.
    pub fn focus(self: *ContentHoverWidget) void {
        self.focused = true;
        self.publishState();
        self.host.request_frame(self.host.context);
    }

    /// Takes ownership of the rendered hover. The controller calls this when
    /// the contents should go away.
    pub fn hide(self: *ContentHoverWidget) void {
        if (self.rendered == null) return;
        self.clearRendered();
        self.publishState();
        self.layout(self.last_cols);
        self.host.request_frame(self.host.context);
    }

    /// Hides through the controller so the current result and decoration are
    /// cleared too. Escape and clicks outside the box go through here.
    pub fn dismiss(self: *ContentHoverWidget) void {
        self.host.hide(self.host.context);
    }

    pub fn isVisible(self: *const ContentHoverWidget) bool {
        return self.rendered != null;
    }

    pub fn isFocused(self: *const ContentHoverWidget) bool {
        return self.focused;
    }

    pub fn isVisibleFromKeyboard(self: *const ContentHoverWidget) bool {
        const rendered = self.rendered orelse return false;
        return rendered.source == .keyboard;
    }

    pub fn position(self: *const ContentHoverWidget) ?Position {
        const rendered = self.rendered orelse return null;
        return rendered.show_at_position;
    }

    pub fn widgetContent(self: *const ContentHoverWidget) ?[]const u8 {
        const rendered = self.rendered orelse return null;
        return rendered.getWidgetContent();
    }

    /// The terminal has no :focus-within selector. Update only the old and
    /// new part's copy control at the focus transition, not during rendering.
    pub fn setFocusedPart(self: *ContentHoverWidget, index: ?usize) void {
        if (self.root) |root| {
            if (self.focused_part) |previous| {
                if (previous != index) setCopyVisibility(root, previous, false);
            }
            if (index) |current| setCopyVisibility(root, current, true);
        }
        self.focused_part = index;
    }

    fn setCopyVisibility(root: *ui.Node, index: usize, visible: bool) void {
        const part = findIndexedTarget(root, "data-hover-part", index) orelse return;
        const button = findCopy(part) orelse return;
        var style = button.style().*;
        style.visibility = if (visible) .visible else .hidden;
        button.setStyle(style) catch {};
    }

    pub fn focusedHoverPartIndex(self: *const ContentHoverWidget) ?usize {
        return self.focused_part;
    }

    pub fn scrollUp(self: *ContentHoverWidget) void {
        self.scrollBy(-1);
    }

    pub fn scrollDown(self: *ContentHoverWidget) void {
        self.scrollBy(1);
    }

    pub fn pageUp(self: *ContentHoverWidget) void {
        self.scrollBy(-@as(isize, @intCast(@max(self.visible_rows, 1))));
    }

    pub fn pageDown(self: *ContentHoverWidget) void {
        self.scrollBy(@as(isize, @intCast(@max(self.visible_rows, 1))));
    }

    pub fn goToTop(self: *ContentHoverWidget) void {
        if (self.scroll_top == 0) return;
        self.scroll_top = 0;
        self.host.request_frame(self.host.context);
    }

    pub fn goToBottom(self: *ContentHoverWidget) void {
        self.setScroll(self.maxScroll());
    }

    pub fn scrollLeft(self: *ContentHoverWidget) void {
        _ = self;
        // The terminal renderer wraps hover contents; there is no horizontal
        // scroll position to change.
    }

    pub fn scrollRight(self: *ContentHoverWidget) void {
        _ = self;
        // See `scrollLeft`.
    }

    fn publishState(self: *ContentHoverWidget) void {
        if (self.host.state_changed) |changed| changed(self.host.context, self.isVisible(), self.isFocused());
    }

    fn clearRendered(self: *ContentHoverWidget) void {
        if (self.rendered) |rendered| rendered.deinit();
        self.rendered = null;
        if (self.root) |root| root.clearTextSelection();
        self.root = null;
        self.focused = false;
        self.setFocusedPart(null);
        self.focused_action = null;
        self.focused_copy = false;
        self.focused_status_action = null;
        self.focused_marker_link = null;
        self.focused_markdown_link = null;
        self.scroll_top = 0;
    }

    fn maxScroll(self: *const ContentHoverWidget) usize {
        return self.content_rows -| self.visible_rows;
    }

    fn scrollBy(self: *ContentHoverWidget, delta: isize) void {
        if (self.maxScroll() == 0) return;
        const maximum = self.maxScroll();
        self.setScroll(offsetClamped(@min(self.scroll_top, maximum), delta, maximum));
    }

    fn setScroll(self: *ContentHoverWidget, value: usize) void {
        const clamped = @min(value, self.maxScroll());
        if (clamped == self.scroll_top) return;
        self.scroll_top = clamped;
        self.host.request_frame(self.host.context);
    }

    fn layout(self: *ContentHoverWidget, cols: usize) void {
        self.last_cols = cols;
        const rendered = self.rendered orelse {
            self.widget_width = 0;
            self.widget_height = 0;
            self.content_width = 0;
            self.content_rows = 0;
            self.visible_rows = 0;
            self.show_scrollbar = false;
            return;
        };

        const text_height = @max(self.host.text_height(self.host.context), 1);
        const max_width = @max(@max(cols * 66 / 100, min_width_cells), 1);
        // Upstream caps the hover at max(editorHeight / 4, 250px, last size)
        // and then clamps to the space available above/below the anchor.
        const global_cap = @min(@max(text_height / 4, 12), text_height);
        var available = global_cap;
        if (self.host.visible_row_of(self.host.context, rendered.show_at_position)) |anchor| {
            const below = text_height -| (anchor +| 1);
            const above = anchor;
            available = switch (self.preference) {
                .above => above,
                .below => below,
                .exact => global_cap,
            };
            if (available < 3) available = @max(above, below);
        }
        const max_height = @max(@min(global_cap, available), 1);
        var content_width = @max(
            rendered.measureWidth(@max(max_width - border_width * 2, 1)),
            self.minimum_width,
        );
        var content_rows = @max(rendered.heightAt(content_width), self.minimum_height);
        const available_rows = max_height -| border_width * 2;
        var show_scrollbar = content_rows > available_rows and content_width > 1;

        // The UI scroll view owns the scrollbar width and the reservation
        // rule. Growing the box gives the bar its own column; only a box
        // already at the editor edge narrows its content.
        var fit = ui.ScrollView.fitWidth(content_width, border_width, show_scrollbar, @min(max_width, cols));
        if (fit.content_width != content_width) {
            content_width = fit.content_width;
            content_rows = @max(rendered.heightAt(content_width), self.minimum_height);
            show_scrollbar = content_rows > available_rows and content_width > 1;
            fit = ui.ScrollView.fitWidth(content_width, border_width, show_scrollbar, @min(max_width, cols));
        }

        self.widget_width = @max(fit.width, border_width * 2 + 1);
        const next_width = @max(fit.content_width, 1);
        if (next_width != self.content_width) if (self.root) |root| root.clearTextSelection();
        self.content_width = next_width;
        self.content_rows = content_rows;
        self.visible_rows = @max(@min(content_rows, available_rows), 1);
        self.show_scrollbar = fit.scrollbar and content_rows > self.visible_rows;
        self.widget_height = self.visible_rows + border_width * 2;
        if (self.widget_height < min_height_cells) {
            self.widget_height = @min(min_height_cells, text_height);
            self.visible_rows = self.widget_height -| border_width * 2;
        }
        if (self.widget_height > text_height) {
            self.widget_height = text_height;
            self.visible_rows = self.widget_height -| border_width * 2;
        }
        if (self.visible_rows == 0) {
            self.widget_height = 0;
        }
        self.updatePreference(rendered.show_at_position, text_height);
        if (self.scroll_top > self.maxScroll()) self.scroll_top = self.maxScroll();
    }

    fn updatePreference(self: *ContentHoverWidget, anchor_position: Position, text_height: usize) void {
        const row = self.host.visible_row_of(self.host.context, anchor_position) orelse {
            self.preference = .below;
            return;
        };
        if (self.prefer_above and row >= self.widget_height) {
            self.preference = .above;
        } else if (row + self.widget_height <= text_height) {
            self.preference = .below;
        } else if (row >= self.widget_height) {
            self.preference = .above;
        } else {
            self.preference = .below;
        }
    }

    fn getId(context: *anyopaque) []const u8 {
        _ = context;
        return widget_id;
    }

    fn getPosition(context: *anyopaque) ?editorBrowser.IContentWidgetPosition {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        const rendered = self.rendered orelse return null;
        return .{
            .position = rendered.show_at_position,
            .preference = switch (self.preference) {
                .above => &.{.above},
                .below => &.{.below},
                .exact => &.{.exact},
            },
        };
    }

    fn width(context: *anyopaque, cols: usize) usize {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        self.layout(cols);
        return self.widget_width;
    }

    fn height(context: *anyopaque) usize {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        self.layout(self.last_cols);
        return self.widget_height;
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        const root = self.root orelse return null;
        if (self.focused_status_action) |index| if (findIndexedTarget(root, "data-hover-status-action", index)) |button| return button;
        if (self.focused_part) |part_index| {
            if (findIndexedTarget(root, "data-hover-part", part_index)) |part| {
                if (self.focused_copy) if (findCopy(part)) |button| return button;
                if (self.focused_action) |action| if (findAction(part, action)) |button| return button;
                if (self.focused_markdown_link) |index| if (findIndexedTarget(part, "data-markdown-hover-link", index)) |link| return link;
                if (self.focused_marker_link) |index| if (findIndexedTarget(part, "data-marker-hover-link", index)) |link| return link;
                return part;
            }
        }
        return root;
    }

    fn findCopy(root: *ui.Node) ?*ui.Node {
        if (root.getAttribute("data-hover-copy") != null) return root;
        var child = root.firstChild();
        while (child) |node| : (child = node.nextSibling()) if (findCopy(node)) |button| return button;
        return null;
    }

    fn actionAt(node: *ui.Node) ?HoverVerbosityAction {
        const value = node.getAttribute("data-hover-verbosity") orelse return null;
        return if (std.mem.eql(u8, value, "increase")) .Increase else .Decrease;
    }

    fn findAction(root: *ui.Node, action: HoverVerbosityAction) ?*ui.Node {
        if (actionAt(root) == action) return root;
        var child = root.firstChild();
        while (child) |node| : (child = node.nextSibling()) if (findAction(node, action)) |button| return button;
        return null;
    }

    fn indexedTarget(node: *ui.Node, attribute: []const u8) ?usize {
        const value = node.getAttribute(attribute) orelse return null;
        if (std.mem.eql(u8, value, "code")) return std.math.maxInt(usize);
        return std.fmt.parseInt(usize, value, 10) catch null;
    }

    fn findIndexedTarget(root: *ui.Node, attribute: []const u8, index: usize) ?*ui.Node {
        if (indexedTarget(root, attribute) == index) return root;
        var child = root.firstChild();
        while (child) |node| : (child = node.nextSibling()) if (findIndexedTarget(node, attribute, index)) |target| return target;
        return null;
    }

    fn targetIndex(self: *const ContentHoverWidget, target: ?*ui.Node, attribute: []const u8) ?usize {
        var current = target;
        while (current) |node| : (current = node.parent) {
            if (node == self.root) break;
            if (indexedTarget(node, attribute)) |index| return index;
        }
        return null;
    }

    fn targetPart(self: *ContentHoverWidget, target: ?*ui.Node) struct { index: ?usize = null, action: ?HoverVerbosityAction = null, copy: bool = false } {
        var result: struct { index: ?usize = null, action: ?HoverVerbosityAction = null, copy: bool = false } = .{};
        var current = target;
        while (current) |node| : (current = node.parent) {
            if (node == self.root) break;
            if (node.getAttribute("data-hover-copy") != null) result.copy = true;
            if (result.action == null) result.action = actionAt(node);
            if (node.getAttribute("data-hover-part")) |value| {
                result.index = std.fmt.parseInt(usize, value, 10) catch null;
                break;
            }
        }
        return .{ .index = result.index, .action = result.action };
    }

    fn beforeNodeRemoved(context: *anyopaque) void {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        self.root = null;
    }

    fn isFocusedCallback(context: *anyopaque) bool {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        return self.focused;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        const rendered = self.rendered orelse return error.NoRenderedHover;

        const widget = try base_hover.HoverWidget.build(doc, &self.scroll_view, .{
            .root_width = self.widget_width -| border_width * 2,
            .root_height = self.widget_height -| border_width * 2,
            .border = border_width,
            .content_width = self.content_width,
            .content_rows = self.content_rows,
            .visible_rows = self.visible_rows,
            .scroll_top = self.scroll_top,
            .scrollbar = self.show_scrollbar,
            .on_scroll = .{ .context = self, .callback = onScrollBar },
        }, self.theme);
        const root = widget.containerDomNode;
        try root.addClass(hover_css.Class.monaco_hover);
        if (self.focused) try root.addClass(hover_css.Class.focused);
        root.asElement().focusable = true;
        try root.addEventListener(.{ .context = self, .key_down = onKey });
        try root.addEventListener(.{ .context = self, .wheel = onWheel });
        try root.addEventListener(.{ .context = self, .focus_in = onFocus, .focus_out = onBlur, .click = onClick });
        self.root = root;
        _ = try rendered.build(doc, widget.contentsDomNode, self.content_width, 0, self.focused_part);
        return root;
    }

    /// Retain the hover root and replace only its freshly built children, so
    /// the root's key/wheel/focus listeners survive a content repaint.
    fn updateContent(context: *anyopaque, doc: *ui.Document, node: *ui.Node) !bool {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context));
        const fresh = try build(context, doc);
        defer fresh.remove();
        node.clearChildren();
        while (fresh.first_child) |child| {
            _ = try node.appendChild(child);
        }
        node.setClasses(fresh.classList()) catch {};
        node.setStyle(fresh.style().*) catch {};
        node.setHoverStyle(fresh.hoverStyle()) catch {};
        node.asElement().focusable = true;
        self.root = node;
        return true;
    }

    fn onScrollBar(context: ?*anyopaque, _: usize, top: usize) void {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context orelse return));
        self.scroll_top = top;
        self.host.request_frame(self.host.context);
    }

    fn onWheel(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context orelse return));
        if (event.default_prevented or event.delta_y == 0 or !self.show_scrollbar) return;
        event.preventDefault();
        event.stopPropagation();
        self.scrollBy(@as(isize, @intCast(event.delta_y)));
    }

    fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context orelse return));
        event.stopPropagation();
        if (event.key == .enter or (event.key == .char and event.key.char == ' ')) {
            if (self.activateTarget(event.target)) {
                event.preventDefault();
                return;
            }
        }
        switch (event.key) {
            .escape => {
                event.preventDefault();
                self.dismiss();
            },
            .up => {
                event.preventDefault();
                self.scrollBy(-1);
            },
            .down => {
                event.preventDefault();
                self.scrollBy(1);
            },
            .page_up => {
                event.preventDefault();
                self.pageUp();
            },
            .page_down => {
                event.preventDefault();
                self.pageDown();
            },
            .home => {
                event.preventDefault();
                self.goToTop();
            },
            .end => {
                event.preventDefault();
                self.goToBottom();
            },
            .tab, .backtab => {
                event.preventDefault();
                if (self.root) |root| {
                    const direction: ui.FocusDirection = if (event.key == .backtab or event.mods.shift) .backward else .forward;
                    if (root.document.moveFocusWithin(root, direction)) return;
                }
                self.focused = false;
                self.setFocusedPart(null);
                self.focused_action = null;
                self.focused_copy = false;
                self.focused_status_action = null;
                self.focused_marker_link = null;
                self.focused_markdown_link = null;
                self.publishState();
                self.host.focus_editor(self.host.context);
            },
            else => {},
        }
    }

    fn activateTarget(self: *ContentHoverWidget, target: ?*ui.Node) bool {
        const selected = self.targetPart(target);
        const index = selected.index orelse return false;
        const action = selected.action orelse return false;
        if (!self.isVisible()) return false;
        const update = self.host.update_verbosity orelse return false;
        update(self.host.context, action, index, true);
        return true;
    }

    fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context orelse return));
        if (self.activateTarget(event.target)) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn onFocus(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context orelse return));
        const selected = self.targetPart(event.target);
        self.focused = true;
        self.setFocusedPart(selected.index);
        self.focused_action = selected.action;
        self.focused_copy = selected.copy;
        self.focused_status_action = self.targetIndex(event.target, "data-hover-status-action");
        self.focused_marker_link = self.targetIndex(event.target, "data-marker-hover-link");
        self.focused_markdown_link = self.targetIndex(event.target, "data-markdown-hover-link");
        self.publishState();
        self.host.request_frame(self.host.context);
    }

    fn onBlur(context: ?*anyopaque, event: *ui.FocusEvent) void {
        const self: *ContentHoverWidget = @ptrCast(@alignCast(context orelse return));
        var related = event.related_target;
        while (related) |node| : (related = node.parent) if (node == self.root) return;
        self.focused = false;
        self.setFocusedPart(null);
        self.focused_action = null;
        self.focused_copy = false;
        self.focused_status_action = null;
        self.focused_marker_link = null;
        self.focused_markdown_link = null;
        self.publishState();
        self.host.request_frame(self.host.context);
    }
};
