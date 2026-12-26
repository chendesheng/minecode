// Port of `src/vs/editor/contrib/suggest/browser/suggestWidget.ts`.
// Pixel measurements use character cells (430px is about 51 columns).
// Thin outlines, shadows and rounded corners do not occupy grid cells.
// Content and overlay widget callbacks replace browser layout observation.
// The terminal creates the element on first placement and can replace the
// owning document. The list lives with that element, including when hidden.
const std = @import("std");
const ui = @import("ui");
const Position = @import("../../../common/core/position.zig").Position;
const browser = @import("../../../browser/editorBrowser.zig");
const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
const milliTimestamp = @import("../../../../base/common/timeCompat.zig").milliTimestamp;
const list = @import("../../../../base/browser/ui/list/listWidget.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const storage = @import("../../../../platform/storage/common/storage.zig");
const CompletionModel = @import("completionModel.zig").CompletionModel;
const SuggestModel = @import("suggestModel.zig").SuggestModel;
const ItemRenderer = @import("suggestWidgetRenderer.zig").ItemRenderer;
const details_api = @import("suggestWidgetDetails.zig");
const SuggestWidgetStatus = @import("suggestWidgetStatus.zig").SuggestWidgetStatus;
const css = @import("media/suggest_css.zig");
pub const Theme = css.Theme;

pub const SuggestWidgetHost = struct {
    context: *anyopaque,
    text_height: *const fn (*anyopaque) usize,
    visible_row_of: *const fn (*anyopaque, Position) ?usize,
    request_frame: *const fn (*anyopaque) void,
    accept: *const fn (*anyopaque) void,
    focus_editor: *const fn (*anyopaque) void,
    io: std.Io,
};

pub const SuggestWidget = struct {
    allocator: std.mem.Allocator,
    model: *SuggestModel,
    host: SuggestWidgetHost,
    storage_service: ?storage.IStorageService = null,
    show_status_bar: bool = false,
    show_inline_details: bool = true,
    show_icons: bool = true,
    fit_width_to_details: bool = false,
    anchor: ?Position = null,
    details_visible: bool = false,
    loading_timeout: window_dispatch.Task = .{},
    details_timeout: window_dispatch.Task = .{},
    loading: bool = false,
    details: details_api.SuggestDetailsOverlay,
    status: SuggestWidgetStatus,
    renderer: ItemRenderer,
    element: ?Element = null,
    theme: Theme = .{},
    on_did_show: Emitter(*SuggestWidget),
    on_did_hide: Emitter(*SuggestWidget),

    const Element = struct {
        root: *ui.Node,
        message: *ui.Node,
        tree: *ui.Node,
        list_node: *ui.Node,
        status_node: *ui.Node,
        suggestions: list.ListWidget,
    };

    pub fn init(allocator: std.mem.Allocator, model: *SuggestModel, host: SuggestWidgetHost) !*SuggestWidget {
        const self = try allocator.create(SuggestWidget);
        self.* = .{
            .allocator = allocator,
            .model = model,
            .host = host,
            .on_did_show = .init(allocator),
            .on_did_hide = .init(allocator),
            .renderer = .{ .widget = self },
            .details = .{ .owner = self },
            .status = .{ .owner = self },
        };
        return self;
    }

    fn rowHeight(_: *anyopaque, _: list.Element) f64 {
        return 1;
    }
    fn templateId(_: *anyopaque, _: list.Element) usize {
        return 0;
    }

    pub fn attachWindow(self: *SuggestWidget, queue: *window_dispatch.Queue) void {
        if (self.loading_timeout.queue == queue) return;
        self.loading_timeout.cancel();
        self.details_timeout.cancel();
        self.loading_timeout = .{ .context = self, .queue = queue, .run = onLoadingTimeout };
        self.details_timeout = .{ .context = self, .queue = queue, .run = onDetailsTimeout };
    }

    pub fn deinit(self: *SuggestWidget) void {
        self.loading_timeout.cancel();
        self.details_timeout.cancel();
        self.details.hide();
        self.status.hide();
        beforeNodeRemoved(self);
        self.on_did_show.deinit();
        self.on_did_hide.deinit();
        self.allocator.destroy(self);
    }

    pub fn interface(self: *SuggestWidget) browser.IContentWidget {
        return .{ .context = self, .get_id = getId, .get_position = getPosition, .width = width, .height = height, .build = build, .update = update, .focus_node = focusNode, .is_focused = isFocused, .allow_editor_overflow = true, .after_render = afterRender, .on_before_node_removed = beforeNodeRemoved };
    }

    // Automatic requests remain hidden while pending. An explicit request
    // displays the loading message only if the provider takes over 50 ms.
    fn showTriggered(self: *SuggestWidget, auto: bool, delay: i64) void {
        if (auto or self.loading or self.loading_timeout.at != null) return;
        self.loading_timeout.schedule(milliTimestamp(self.host.io) + delay);
    }

    fn onLoadingTimeout(context: *anyopaque, _: i64, _: bool) bool {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        if (!self.model.isLoading() or self.suggestionCount() != 0) return false;
        self.loading = true;
        self.host.request_frame(self.host.context);
        return true;
    }

    fn onDetailsTimeout(context: *anyopaque, _: i64, _: bool) bool {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        if (!self.details_visible or self.model.resolving == null) return false;
        self.details.showLoading();
        self.host.request_frame(self.host.context);
        return true;
    }

    pub fn show(self: *SuggestWidget, anchor: Position) void {
        const was_visible = self.anchor != null;
        self.anchor = anchor;
        if (!was_visible) {
            if (self.storage_service) |service| self.details_visible = std.mem.eql(u8, service.get("expandSuggestionDocs", .profile, "false") orelse "false", "true");
            self.on_did_show.fire(self) catch {};
        }
        self.showSuggestions() catch self.hide();
    }

    fn suggestionCount(self: *const SuggestWidget) usize {
        const model = self.model.completionModel() orelse return 0;
        return model.count();
    }

    fn spliceSuggestions(self: *SuggestWidget, suggestions: *list.ListWidget, model: *const CompletionModel) !void {
        const elements = try self.allocator.alloc(list.Element, model.count());
        defer self.allocator.free(elements);
        for (model.filtered.items, elements) |item, *element| element.* = item;
        try suggestions.splice(0, suggestions.count(), elements);
        suggestions.view.setViewportHeight(@floatFromInt(self.visibleRows()));
        suggestions.setSelection(if (model.selected() != null) model.selection else null);
    }

    fn showSuggestions(self: *SuggestWidget) !void {
        const model = self.model.completionModel() orelse return;
        if (self.element) |*element| try self.spliceSuggestions(&element.suggestions, model);
        if (model.isEmpty() and self.model.isLoading()) {
            self.showTriggered(self.model.trigger != .explicit, 50);
        } else {
            self.loading_timeout.cancel();
            self.loading = false;
        }
        try self.onListFocus();
    }

    fn onListFocus(self: *SuggestWidget) !void {
        const started = self.model.resolveSelected() catch false;
        if (self.model.resolving == null) {
            self.details_timeout.cancel();
            if (self.details_visible) self.details.show() else self.details.hide();
        } else if (started) {
            self.details.hide();
            self.details_timeout.schedule(milliTimestamp(self.host.io) + 250);
        }
        if (self.statusBarHeight() != 0) try self.status.show() else self.status.hide();
    }

    pub fn select(self: *SuggestWidget, index: usize) void {
        if (self.model.select(index)) self.host.accept(self.host.context);
    }

    pub fn hide(self: *SuggestWidget) void {
        const was_visible = self.anchor != null;
        self.anchor = null;
        self.loading_timeout.cancel();
        self.details_timeout.cancel();
        self.loading = false;
        self.details.hide();
        self.details.placeAtAnchor(null);
        self.status.hide();
        if (self.element) |*element| {
            const suggestions = &element.suggestions;
            suggestions.splice(0, suggestions.count(), &.{}) catch {};
        }
        if (was_visible) self.on_did_hide.fire(self) catch {};
    }

    pub fn setTheme(self: *SuggestWidget, theme: Theme) void {
        self.theme = theme;
        if (self.element) |element| {
            const doc = element.root.ownerDocument();
            css.registerTheme(doc, theme) catch {};
            // Unfocused rows paint their symbol color as an inline style from
            // the color theme, so refresh the rendered rows with the new palette.
            _ = update(self, doc, element.root) catch {};
        }
    }

    pub fn scrollBy(self: *SuggestWidget, delta: isize) void {
        const element = if (self.element) |*value| value else return;
        element.suggestions.view.scrollBy(@floatFromInt(delta));
        self.host.request_frame(self.host.context);
    }

    fn statusBarHeight(self: *const SuggestWidget) usize {
        return @intFromBool(self.show_status_bar and self.suggestionCount() > 0);
    }

    pub fn visibleRows(self: *const SuggestWidget) usize {
        const available = self.host.text_height(self.host.context) -| self.statusBarHeight();
        return @min(self.suggestionCount(), 12, @max(available, 1));
    }

    fn getId(_: *anyopaque) []const u8 {
        return "editor.contrib.suggestWidget";
    }

    // SuggestContext.Visible is set by _show, not when a request starts.
    pub fn isVisible(self: *const SuggestWidget) bool {
        return self.anchor != null and (self.suggestionCount() > 0 or self.loading or
            (self.model.isExplicitEmpty() and !self.model.isLoading()));
    }

    fn getPosition(context: *anyopaque) ?browser.IContentWidgetPosition {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        if (!self.isVisible()) return null;
        const anchor = self.anchor.?;
        const row = self.host.visible_row_of(self.host.context, anchor) orelse return null;
        const below = row + height(context) + 1 <= self.host.text_height(self.host.context);
        return .{ .position = anchor, .preference = if (below) &.{ .below, .above } else &.{ .above, .below } };
    }

    fn afterRender(context: *anyopaque, rect: ?ui.Rect) void {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        self.details.placeAtAnchor(rect);
    }

    fn width(context: *anyopaque, cols: usize) usize {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        if (self.anchor == null) return 0;
        if (self.suggestionCount() == 0) return @min(cols, 20);
        var wanted: usize = 51;
        if (self.fit_width_to_details) {
            if (self.model.completionModel()) |model| for (model.filtered.items) |item| {
                const detail = if (item.structured_label) item.label_description else item.detail;
                wanted = @max(wanted, ui.text.width(item.label) + ui.text.width(item.label_detail orelse "") + ui.text.width(detail orelse "") + 6);
            };
        }
        return @min(wanted, cols);
    }

    pub fn toggleDetails(self: *SuggestWidget) void {
        if (!self.details_visible and !details_api.canExpandCompletionItem(self.model.selectedItem())) return;
        self.details_visible = !self.details_visible;
        if (self.storage_service) |service| service.store("expandSuggestionDocs", .{ .boolean = self.details_visible }, .profile, .user) catch {};
        if (self.details_visible) self.details.show() else self.details.hide();
        self.status.refresh() catch {};
        self.host.focus_editor(self.host.context);
        self.host.request_frame(self.host.context);
    }

    pub fn toggleDetailsFocus(self: *SuggestWidget) void {
        if (!self.details_visible) self.toggleDetails();
        if (!self.details.isVisible()) return;
        self.details.widget.focused = !self.details.widget.focused;
        self.host.request_frame(self.host.context);
    }

    pub fn setShowStatusBar(self: *SuggestWidget, value: bool) void {
        self.show_status_bar = value;
    }

    fn height(context: *anyopaque) usize {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        return if (self.anchor == null) 0 else @max(self.visibleRows(), 1) + self.statusBarHeight();
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        return if (self.element) |element| element.root else null;
    }

    fn beforeNodeRemoved(context: *anyopaque) void {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        if (self.element) |*element| element.suggestions.deinit();
        self.element = null;
    }

    fn isFocused(_: *anyopaque) bool {
        return false;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        try css.registerTheme(doc, self.theme);
        const root = try doc.createElement(.div);
        errdefer root.remove();
        try root.addClass(css.Class.suggest_widget);
        const message = try css.append(root, .div, .message);
        const tree = try css.append(root, .div, .tree);
        self.element = .{
            .root = root,
            .message = message,
            .tree = tree,
            .list_node = try css.append(tree, .div, .monaco_list),
            .status_node = try css.append(root, .div, .suggest_status_bar),
            .suggestions = list.ListWidget.init(self.allocator, .{ .context = self, .get_height = rowHeight, .get_template_id = templateId }),
        };
        errdefer beforeNodeRemoved(self);
        const suggestions = &self.element.?.suggestions;
        suggestions.view.setDomRenderer(self.renderer.interface());
        suggestions.setFocus(true);
        if (self.model.completionModel()) |model| try self.spliceSuggestions(suggestions, model);
        _ = try update(context, doc, root);
        return root;
    }

    fn update(context: *anyopaque, doc: *ui.Document, node: *ui.Node) !bool {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        const element = &self.element.?;
        const empty = element.suggestions.count() == 0;
        const status_bar = self.statusBarHeight() > 0;
        try css.set(node, .shows_details, self.details.isVisible());
        try css.set(node, .no_icons, !self.show_icons);
        try css.set(node, .fit_width_to_details, self.fit_width_to_details);
        try css.set(element.message, .hidden, !empty);
        try css.set(element.tree, .hidden, empty);
        try css.set(element.status_node, .with_status_bar, status_bar);
        if (empty) {
            try element.message.setTextContent(if (self.model.isLoading()) "Loading…" else "No suggestions");
        } else {
            try element.suggestions.view.renderDom(doc, element.list_node, ui.Rect.fromFloats(0, 0, @floatFromInt(width(context, doc.cols)), @floatFromInt(self.visibleRows())), self.theme.background);
            if (status_bar) try self.status.render(element.status_node);
        }
        return true;
    }
};
