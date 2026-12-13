// Port of the terminal subset of
// `src/vs/editor/contrib/suggest/browser/suggestWidget.ts`.
//
// Terminal adaptation: a content widget anchored below/above the caret. It
// draws a windowed list of rows with a one-cell scrollbar, selection
// background and mouse listeners, plus a plain-text documentation pane.

const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const std = @import("std");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const Position = @import("../../../common/core/position.zig").Position;
const editorBrowser = @import("../../../browser/editorBrowser.zig");
const completion = @import("../../../common/languages/completion.zig");
const SuggestModel = @import("./suggestModel.zig").SuggestModel;

const background = ui.Color{ .r = 30, .g = 31, .b = 38 };
const foreground = ui.Color{ .r = 220, .g = 220, .b = 220 };
const dim_foreground = ui.Color{ .r = 140, .g = 142, .b = 150 };
const selected_background = ui.Color{ .r = 58, .g = 62, .b = 82 };
const selected_foreground = ui.Color{ .r = 255, .g = 255, .b = 255 };
const scrollbar_foreground = ui.Color{ .r = 160, .g = 160, .b = 170 };

/// Upstream `SuggestWidget` shows at most 12 items by default and then clamps
/// to the available editor height.
const max_visible_rows: usize = 12;
const markdown = @import("../../../common/markdown/markdownTerminalRenderer.zig");
const filters = @import("../../../../base/common/filters.zig");
const border_cells: usize = 1;
const min_width: usize = 20;
const max_width: usize = 72;

pub const SuggestWidgetHost = struct {
    context: *anyopaque,
    text_height: *const fn (context: *anyopaque) usize,
    visible_row_of: *const fn (context: *anyopaque, position: Position) ?usize,
    request_frame: *const fn (context: *anyopaque) void,
    io: std.Io,
};

const RowHit = struct {
    widget: *SuggestWidget,
    index: usize,
};

pub const Theme = struct {
    background: ui.Color = .{ .r = 30, .g = 31, .b = 38 },
    foreground: ui.Color = .{ .r = 220, .g = 220, .b = 220 },
    dim_foreground: ui.Color = .{ .r = 140, .g = 142, .b = 150 },
    selected_background: ui.Color = .{ .r = 58, .g = 62, .b = 82 },
    selected_foreground: ui.Color = .{ .r = 255, .g = 255, .b = 255 },
    scrollbar_foreground: ui.Color = .{ .r = 160, .g = 160, .b = 170 },
    icons: ?icon_presentation.IIconPresenter = null,
    border: ui.Color = .{ .r = 69, .g = 69, .b = 69 },
    focus_border: ui.Color = .{ .r = 0, .g = 122, .b = 204 },
    selected_icon: ui.Color = .{ .r = 255, .g = 255, .b = 255 },
    status_foreground: ui.Color = .{ .r = 204, .g = 204, .b = 204 },
    highlight: ui.Color = .{ .r = 140, .g = 142, .b = 150 },
    focus_highlight: ui.Color = .{ .r = 140, .g = 142, .b = 150 },
};

pub const SuggestWidget = struct {
    allocator: Allocator,
    model: *SuggestModel,
    host: SuggestWidgetHost,
    show_status_bar: bool = true,
    /// Rows reserved for the details panel when it moves below the list.
    details_below_rows: usize = 0,
    anchor: ?Position = null,
    focused: bool = false,
    details_visible: bool = true,
    details_focused: bool = false,
    details_node: ?*ui.Node = null,
    scroll_top: usize = 0,
    root: ?*ui.Node = null,
    theme: Theme = .{},
    on_did_show: @import("../../../../base/common/event.zig").Emitter(*SuggestWidget),
    on_did_hide: @import("../../../../base/common/event.zig").Emitter(*SuggestWidget),

    pub fn init(allocator: Allocator, model: *SuggestModel, host: SuggestWidgetHost) !*SuggestWidget {
        const self = try allocator.create(SuggestWidget);
        self.* = .{ .allocator = allocator, .model = model, .host = host, .on_did_show = .init(allocator), .on_did_hide = .init(allocator) };
        return self;
    }

    pub fn deinit(self: *SuggestWidget) void {
        self.on_did_show.deinit();
        self.on_did_hide.deinit();
        self.allocator.destroy(self);
    }

    pub fn interface(self: *SuggestWidget) editorBrowser.IContentWidget {
        return .{
            .context = self,
            .get_id = getId,
            .get_position = getPosition,
            .width = width,
            .height = height,
            .build = build,
            .update = update,
            .focus_node = focusNode,
            .is_focused = isFocused,
            .on_before_node_removed = beforeNodeRemoved,
        };
    }

    pub fn show(self: *SuggestWidget, anchor: Position) void {
        const was_visible = self.anchor != null;
        self.anchor = anchor;
        if (self.root) |root| root.clearTextSelection();
        self.focused = false;
        if (!was_visible) self.on_did_show.fire(self) catch {};
    }

    pub fn hide(self: *SuggestWidget) void {
        const was_visible = self.anchor != null;
        self.anchor = null;
        if (self.root) |root| root.clearTextSelection();
        self.focused = false;
        self.details_focused = false;
        self.details_node = null;
        self.scroll_top = 0;
        self.root = null;
        if (was_visible) self.on_did_hide.fire(self) catch {};
    }

    pub fn setTheme(self: *SuggestWidget, theme: Theme) void {
        self.theme = theme;
    }

    pub fn scrollBy(self: *SuggestWidget, delta: isize) void {
        const count = self.itemCount();
        const visible = self.visibleRows();
        const max_top = count -| visible;
        self.scroll_top = offsetClamped(self.scroll_top, delta, max_top);
        self.host.request_frame(self.host.context);
    }

    fn itemCount(self: *const SuggestWidget) usize {
        const model = self.model.completionModel() orelse return 0;
        return model.count();
    }

    pub fn visibleRows(self: *const SuggestWidget) usize {
        const count = self.itemCount();
        if (count == 0) return if (self.model.isExplicitEmpty() or self.model.isLoading()) 1 else 0;
        const available = self.host.text_height(self.host.context) -| border_cells * 2;
        return @min(@min(count, max_visible_rows), @max(available, 1));
    }

    fn ensureSelectionVisible(self: *SuggestWidget) void {
        const visible = self.visibleRows();
        if (visible == 0) {
            self.scroll_top = 0;
            return;
        }
        const selection = if (self.model.completionModel()) |model| model.selection else 0;
        if (selection < self.scroll_top) self.scroll_top = selection;
        if (selection >= self.scroll_top + visible) self.scroll_top = selection + 1 - visible;
    }

    fn getId(_: *anyopaque) []const u8 {
        return "editor.contrib.suggestWidget";
    }

    fn getPosition(context: *anyopaque) ?editorBrowser.IContentWidgetPosition {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        const anchor = self.anchor orelse return null;
        const height_value = height(context);
        const row = self.host.visible_row_of(self.host.context, anchor) orelse return null;
        const text_height = self.host.text_height(self.host.context);
        const preference: editorBrowser.ContentWidgetPositionPreference =
            if (row + height_value + 1 <= text_height) .below else .above;
        return .{ .position = anchor, .preference = if (preference == .below) &.{.below} else &.{.above} };
    }

    /// Renders documentation through the terminal markdown renderer; raw
    /// source rows remain the fallback if parsing fails.
    fn buildDetailsRows(self: *SuggestWidget, doc: *ui.Document, panel: *ui.Node, docs: []const u8, max_rows: usize) !void {
        if (max_rows == 0) return;
        var parsed = markdown.parseWithOptions(self.allocator, self.host.io, docs, .{
            .text_color = self.theme.foreground,
            .code_fence_fallback_language = "plaintext",
        }) catch {
            var lines = std.mem.splitScalar(u8, docs, '\n');
            var count: usize = 0;
            while (lines.next()) |line| {
                if (count >= max_rows) break;
                const row = try doc.createElement(.div);
                try row.setStyle(.{ .height = .{ .cells = 1 }, .white_space = .pre, .flex_shrink = 0, .overflow = .hidden });
                const text = try doc.createText(line);
                try text.setStyle(.{ .color = self.theme.dim_foreground });
                _ = try row.appendChild(text);
                try ui.text_selection.markRow(row);
                _ = try panel.appendChild(row);
                count += 1;
            }
            return;
        };
        defer parsed.deinit();
        var lists: markdown.ListDom = .{};
        for (parsed.lines[0..@min(parsed.lines.len, max_rows)]) |line| {
            const row = try doc.createElement(.div);
            try row.setStyle(.{ .height = .{ .cells = 1 }, .white_space = .pre, .flex_shrink = 0, .overflow = .hidden });
            for (line.spans) |span| {
                _ = try row.appendChild(try span.createNode(doc));
            }
            try ui.text_selection.markRow(row);
            const row_parent = try lists.parentFor(panel, line.list_item);
            _ = try row_parent.appendChild(row);
        }
    }

    fn appendFuzzyLabel(doc: *ui.Document, parent: *ui.Node, text: []const u8, positions: []const usize, color: ui.Color, match_color: ui.Color) !void {
        var last: usize = 0;
        for (positions) |position| {
            if (position < last or position >= text.len) continue;
            try appendLabelText(doc, parent, text[last..position], color, false);
            try appendLabelText(doc, parent, text[position .. position + 1], match_color, true);
            last = position + 1;
        }
        try appendLabelText(doc, parent, text[last..], color, false);
    }

    fn appendLabelText(doc: *ui.Document, parent: *ui.Node, text: []const u8, color: ui.Color, matched: bool) !void {
        if (text.len == 0) return;
        const node = try doc.createText(text);
        if (matched) {
            try node.setStyle(.{ .color = color, .underline = true, .bold = true });
        } else try node.setStyle(.{ .color = color });
        _ = try parent.appendChild(node);
    }

    fn lineCount(text: []const u8) usize {
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |_| count += 1;
        return count;
    }

    fn listWidth(self: *const SuggestWidget, cols: usize) usize {
        var longest: usize = 0;
        if (self.model.completionModel()) |model| {
            for (model.filtered.items) |item| {
                longest = @max(longest, item.label.len + (if (item.label_detail) |detail| detail.len else 0) + (if (item.label_description orelse item.detail) |description| description.len + 2 else 0));
            }
        }
        const wanted = @max(min_width, longest + 5 + border_cells);
        return @min(@min(wanted, max_width), cols);
    }

    fn selectedDetails(self: *const SuggestWidget) ?[]const u8 {
        if (!self.details_visible) return null;
        const item = self.model.selectedItem() orelse return null;
        if (item.documentation) |docs| {
            if (docs.len > 0) return docs;
        }
        if (item.detail) |detail| {
            if (detail.len > 0 and !std.mem.eql(u8, detail, item.label)) return detail;
        }
        return null;
    }

    fn width(context: *anyopaque, cols: usize) usize {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        if (!self.model.isOpen()) return 0;
        const list = self.listWidth(cols);
        const details = self.selectedDetails();
        if (details == null or cols < list + 16) {
            self.details_below_rows = if (details) |docs| @min(6, lineCount(docs) + 1) else 0;
            return list;
        }
        self.details_below_rows = 0;
        return @min(cols, list + @min(40, cols / 2));
    }

    pub fn toggleDetails(self: *SuggestWidget) void {
        self.details_visible = !self.details_visible;
        if (!self.details_visible) {
            if (self.root) |root| root.clearTextSelection();
            self.details_focused = false;
            self.focused = false;
        }
        self.host.request_frame(self.host.context);
    }

    pub fn toggleDetailsFocus(self: *SuggestWidget) void {
        if (!self.details_visible) self.details_visible = true;
        if (self.selectedDetails() == null) return;
        self.details_focused = !self.details_focused;
        self.focused = self.details_focused;
        self.host.request_frame(self.host.context);
    }

    pub fn setShowStatusBar(self: *SuggestWidget, value: bool) void {
        self.show_status_bar = value;
    }

    fn height(context: *anyopaque) usize {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        if (!self.model.isOpen()) return 0;
        const rows = self.visibleRows();
        return @max(rows, 1) + border_cells * 2 + @intFromBool(self.show_status_bar) + self.details_below_rows;
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        return if (self.details_focused or self.hasSelection()) self.details_node orelse self.root else self.root;
    }

    fn beforeNodeRemoved(context: *anyopaque) void {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        self.root = null;
        self.details_node = null;
    }

    fn isFocused(context: *anyopaque) bool {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        return self.focused or self.hasSelection();
    }

    fn hasSelection(self: *const SuggestWidget) bool {
        return if (self.root) |root| root.hasTextSelection() else false;
    }

    /// Retain the widget root across frames and move the rebuilt children
    /// into it, so focus and container-local listeners survive a repaint.
    fn update(context: *anyopaque, doc: *ui.Document, node: *ui.Node) !bool {
        const fresh = try build(context, doc);
        defer fresh.remove();
        node.clearChildren();
        try node.setStyle(fresh.style().*);
        node.asElement().focusable = fresh.asElement().focusable;
        var child = fresh.first_child;
        while (child) |current| {
            child = current.next;
            _ = try node.appendChild(current);
        }
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        self.root = node;
        return true;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *SuggestWidget = @ptrCast(@alignCast(context));
        self.ensureSelectionVisible();
        const width_value = width(context, doc.cols);
        const details = self.selectedDetails();
        const list_width = if (details != null and width_value > self.listWidth(doc.cols))
            self.listWidth(doc.cols)
        else
            width_value;

        const root = try doc.createElement(.div);
        self.root = root;
        self.details_node = null;
        root.asElement().focusable = true;
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .display = .flex,
            .flex_direction = .column,
            .background = self.theme.background,
            .user_select = if (details != null) .text else .none,
            .overflow = .hidden,
        });

        // Upstream uses a one-cell border around the suggest list. The
        // terminal widget reserves the same space with fixed flex spacers.
        const top = try doc.createElement(.div);
        try top.setStyle(.{ .height = .{ .cells = 1 }, .flex_shrink = 0, .background = if (self.focused) self.theme.focus_border else self.theme.border });
        _ = try root.appendChild(top);

        const count = self.itemCount();
        const visible = self.visibleRows();
        if (count == 0) {
            const message = try doc.createElement(.div);
            try message.setStyle(.{
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .padding = .{ .left = 1 },
                .overflow = .hidden,
            });
            const text = try doc.createText(if (self.model.isLoading()) "Loading…" else "No suggestions");
            try text.setStyle(.{ .color = self.theme.dim_foreground });
            _ = try message.appendChild(text);
            _ = try root.appendChild(message);

            const rest = try doc.createElement(.div);
            try rest.setStyle(.{ .flex_grow = 1 });
            _ = try root.appendChild(rest);
            return root;
        }

        // `.suggest-widget` is a flex column: border row, body, border row.
        const body = try doc.createElement(.div);
        try body.setStyle(.{
            .display = .flex,
            .align_items = .flex_start,
            .height = .{ .cells = @floatFromInt(visible) },
            .flex_grow = 1,
            .overflow = .hidden,
        });
        _ = try root.appendChild(body);

        const list = try doc.createElement(.div);
        try list.setStyle(.{
            .position = .relative,
            .width = .{ .cells = @floatFromInt(list_width) },
            .user_select = .none,
            .height = .{ .cells = @floatFromInt(visible) },
            .display = .flex,
            .flex_direction = .column,
            .overflow = .hidden,
        });
        _ = try body.appendChild(list);

        const selection = if (self.model.completionModel()) |model| model.selection else 0;
        const model = self.model.completionModel().?;
        var row: usize = 0;
        while (row < visible) : (row += 1) {
            const index = self.scroll_top + row;
            if (index >= model.filtered.items.len) break;
            const item = model.filtered.items[index];
            const selected = index == selection;

            // Upstream's `.monaco-list-row > .contents > .main` is a flex row
            // with a fixed icon, a growing label and a right-aligned detail.
            const row_node = try doc.createElement(.div);
            try row_node.setStyle(.{
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .display = .flex,
                .align_items = .center,
                .gap = .{ .column = 1 },
                .padding = .{ .left = 1, .right = 1 },
                .overflow = .hidden,
                .background = if (selected) self.theme.selected_background else null,
                .pointer = .pointer,
            });

            const kind = try doc.createElement(.div);
            try kind.setStyle(.{
                .width = .{ .cells = 2 },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .flex_shrink = 0,
            });
            const kind_icon = kindIcon(item.kind);
            const kind_text = try doc.createText(if (self.theme.icons) |icons| icons.resolveIcon(kind_icon) else kind_icon.fallback);
            try kind_text.setStyle(.{ .color = if (selected) self.theme.selected_icon else self.theme.dim_foreground });
            _ = try kind.appendChild(kind_text);
            _ = try row_node.appendChild(kind);

            const label = try doc.createElement(.div);
            try label.setStyle(.{
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .flex_grow = 1,
                .flex_basis = .{ .cells = 0 },
                .overflow = .hidden,
            });
            const label_color = if (selected) self.theme.selected_foreground else self.theme.foreground;
            const prefix = if (self.model.completionModel()) |completion_model| completion_model.prefix else "";
            var highlighted = false;
            if (prefix.len > 0) {
                if (filters.fuzzyScoreWithPositions(self.allocator, prefix, item.label) catch null) |matched| {
                    defer self.allocator.free(matched.positions);
                    if (matched.positions.len > 0) {
                        const match_color = if (selected) self.theme.focus_highlight else self.theme.highlight;
                        try appendFuzzyLabel(doc, label, item.label, matched.positions, label_color, match_color);
                        highlighted = true;
                    }
                }
            }
            if (!highlighted) try appendLabelText(doc, label, item.label, label_color, false);
            if (item.label_detail) |detail| {
                const suffix = try doc.createText(detail);
                try suffix.setStyle(.{ .color = self.theme.dim_foreground });
                _ = try label.appendChild(suffix);
            }
            _ = try row_node.appendChild(label);

            if (item.label_description orelse item.detail) |detail| {
                const detail_node = try doc.createElement(.div);
                try detail_node.setStyle(.{
                    .width = .{ .cells = @floatFromInt(@max(list_width / 2, 1)) },
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .flex_shrink = 0,
                    .text_align = .right,
                    .overflow = .hidden,
                });
                const detail_text = try doc.createText(detail);
                try detail_text.setStyle(.{ .color = self.theme.dim_foreground });
                _ = try detail_node.appendChild(detail_text);
                _ = try row_node.appendChild(detail_node);
            }

            const hit = try doc.arena.allocator().create(RowHit);
            hit.* = .{ .widget = self, .index = index };
            try row_node.addEventListener(.{
                .context = hit,
                .mouse_down = onRowDown,
                .wheel = onWheel,
            });
            _ = try list.appendChild(row_node);
        }

        if (count > visible) {
            const bar = try doc.createElement(.div);
            try bar.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(list_width -| 1) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = 1 },
                .height = .{ .percent = 100 },
            });
            const thumb_row = if (count > 1)
                @min(visible - 1, self.scroll_top * visible / @max(count, 1))
            else
                0;
            const text = try doc.createText("█");
            try text.setStyle(.{ .color = self.theme.scrollbar_foreground });
            const span = try doc.createElement(.div);
            try span.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(thumb_row) },
                .width = .{ .cells = 1 },
                .height = .{ .cells = 1 },
                .white_space = .pre,
            });
            _ = try span.appendChild(text);
            _ = try bar.appendChild(span);
            _ = try list.appendChild(bar);
        }

        if (details) |docs| {
            if (list_width < width_value) {
                // Upstream's `.suggest-details` sits beside the list; the
                // terminal separator is a one-cell left border.
                const separator = try doc.createElement(.div);
                try separator.setStyle(.{
                    .width = .{ .cells = 1 },
                    .height = .{ .cells = @floatFromInt(visible + 1) },
                    .flex_shrink = 0,
                    .border = .{ .left = 1 },
                    .border_color = self.theme.dim_foreground,
                });
                _ = try body.appendChild(separator);

                const panel = try doc.createElement(.div);
                panel.asElement().focusable = true;
                self.details_node = panel;
                try panel.setStyle(.{
                    .display = .flex,
                    .flex_direction = .column,
                    .height = .{ .cells = @floatFromInt(visible + 1) },
                    .flex_grow = 1,
                    .padding = .{ .right = 1 },
                    .overflow = .hidden,
                });
                _ = try body.appendChild(panel);

                const header = try doc.createElement(.div);
                try header.setStyle(.{
                    .height = .{ .cells = 1 },
                    .white_space = .pre,
                    .flex_shrink = 0,
                    .overflow = .hidden,
                });
                const header_text = try doc.createText(if (self.model.selectedItem()) |item| item.label else "");
                try header_text.setStyle(.{ .color = self.theme.foreground, .bold = true });
                _ = try header.appendChild(header_text);
                _ = try panel.appendChild(header);

                try self.buildDetailsRows(doc, panel, docs, visible);
            }
        }

        if (details) |docs| {
            if (self.details_below_rows > 0) {
                const panel = try doc.createElement(.div);
                panel.asElement().focusable = true;
                self.details_node = panel;
                try panel.setStyle(.{
                    .display = .flex,
                    .flex_direction = .column,
                    .height = .{ .cells = @floatFromInt(self.details_below_rows) },
                    .flex_shrink = 0,
                    .padding = .{ .left = 1, .right = 1 },
                    .background = self.theme.background,
                    .overflow = .hidden,
                });
                const header = try doc.createElement(.div);
                try header.setStyle(.{ .height = .{ .cells = 1 }, .white_space = .pre, .flex_shrink = 0, .overflow = .hidden });
                const header_text = try doc.createText(if (self.model.selectedItem()) |item| item.label else "");
                try header_text.setStyle(.{ .color = self.theme.foreground, .bold = true });
                _ = try header.appendChild(header_text);
                _ = try panel.appendChild(header);
                try self.buildDetailsRows(doc, panel, docs, self.details_below_rows -| 1);
                _ = try root.appendChild(panel);
            }
        }

        if (self.show_status_bar) {
            const status = try doc.createElement(.div);
            try status.setStyle(.{
                .height = .{ .cells = 1 },
                .flex_shrink = 0,
                .white_space = .pre,
                .padding = .{ .left = 1, .right = 1 },
                .background = self.theme.background,
                .user_select = .none,
                .overflow = .hidden,
            });
            if (self.model.selectedItem()) |selected_item| {
                if (selected_item.documentation != null) {
                    const read_more = try doc.createText("Read more");
                    try read_more.setStyle(.{ .color = self.theme.status_foreground });
                    _ = try status.appendChild(read_more);
                }
            }
            _ = try root.appendChild(status);
        }
        return root;
    }
};

fn onRowDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
    const hit: *RowHit = @ptrCast(@alignCast(context orelse return));
    _ = hit.widget.model.select(hit.index);
    _ = hit.widget.model.resolveSelected() catch {};
    hit.widget.focused = true;
    hit.widget.host.request_frame(hit.widget.host.context);
    _ = event;
}

fn onWheel(context: ?*anyopaque, event: *ui.MouseEvent) void {
    const hit: *RowHit = @ptrCast(@alignCast(context orelse return));
    const delta: isize = if (event.delta_y > 0) 3 else if (event.delta_y < 0) -3 else 0;
    if (delta == 0) return;
    hit.widget.scrollBy(delta);
    event.preventDefault();
}

/// Upstream kind-to-codicon mapping plus the terminal fallback for each kind.
fn kindIcon(kind: completion.CompletionItemKind) icon_presentation.Icon {
    return switch (kind) {
        .Method => icon_presentation.codicon(codicons.Codicon.symbolMethod, "M"),
        .Function => icon_presentation.codicon(codicons.Codicon.symbolMethod, "ƒ"),
        .Constructor => icon_presentation.codicon(codicons.Codicon.symbolMethod, "C"),
        .Field => icon_presentation.codicon(codicons.Codicon.symbolField, "F"),
        .Variable => icon_presentation.codicon(codicons.Codicon.symbolVariable, "V"),
        .Class => icon_presentation.codicon(codicons.Codicon.symbolClass, "C"),
        .Struct => icon_presentation.codicon(codicons.Codicon.symbolStructure, "S"),
        .Interface => icon_presentation.codicon(codicons.Codicon.symbolInterface, "I"),
        .Module => icon_presentation.codicon(codicons.Codicon.symbolNamespace, "N"),
        .Property => icon_presentation.codicon(codicons.Codicon.symbolProperty, "P"),
        .Event => icon_presentation.codicon(codicons.Codicon.symbolEvent, "E"),
        .Operator => icon_presentation.codicon(codicons.Codicon.symbolOperator, "O"),
        .Unit => icon_presentation.codicon(codicons.Codicon.symbolRuler, "U"),
        .Value => icon_presentation.codicon(codicons.Codicon.symbolEnum, "V"),
        .Constant => icon_presentation.codicon(codicons.Codicon.symbolConstant, "C"),
        .Enum => icon_presentation.codicon(codicons.Codicon.symbolEnum, "E"),
        .EnumMember => icon_presentation.codicon(codicons.Codicon.symbolEnumMember, "E"),
        .Keyword => icon_presentation.codicon(codicons.Codicon.symbolKeyword, "K"),
        .Text => icon_presentation.codicon(codicons.Codicon.symbolKey, "T"),
        .Color => icon_presentation.codicon(codicons.Codicon.symbolColor, "C"),
        .File => icon_presentation.codicon(codicons.Codicon.symbolFile, "F"),
        .Reference => icon_presentation.codicon(codicons.Codicon.goToFile, "R"),
        .Customcolor => icon_presentation.codicon(codicons.Codicon.symbolColor, "C"),
        .Folder => icon_presentation.codicon(codicons.Codicon.folder, "D"),
        .TypeParameter => icon_presentation.codicon(codicons.Codicon.symbolParameter, "T"),
        .User => icon_presentation.codicon(codicons.Codicon.account, "U"),
        .Issue => icon_presentation.codicon(codicons.Codicon.issues, "!"),
        .Tool => icon_presentation.codicon(codicons.Codicon.tools, "T"),
        .Snippet => icon_presentation.codicon(codicons.Codicon.symbolSnippet, "S"),
    };
}

fn kindLetter(kind: completion.CompletionItemKind) []const u8 {
    return switch (kind) {
        .Method => "M",
        .Function => "ƒ",
        .Constructor => "C",
        .Field => "F",
        .Variable => "V",
        .Class => "C",
        .Struct => "S",
        .Interface => "I",
        .Module => "N",
        .Property => "P",
        .Event => "E",
        .Operator => "O",
        .Unit => "U",
        .Value => "V",
        .Constant => "C",
        .Enum => "E",
        .EnumMember => "E",
        .Keyword => "K",
        .Text => "T",
        .Color => "C",
        .File => "F",
        .Reference => "R",
        .Customcolor => "C",
        .Folder => "D",
        .TypeParameter => "T",
        .User => "U",
        .Issue => "!",
        .Tool => "T",
        .Snippet => "S",
    };
}

test "suggestWidget: kind letters" {
    try std.testing.expectEqualStrings("M", kindLetter(.Method));
    try std.testing.expectEqualStrings("K", kindLetter(.Keyword));
    try std.testing.expectEqualStrings("M", kindIcon(.Method).fallback);
    try std.testing.expectEqualStrings("ƒ", kindIcon(.Function).fallback);
    try std.testing.expectEqualStrings("C", kindIcon(.Class).fallback);
    try std.testing.expectEqualStrings("S", kindIcon(.Snippet).fallback);
    try std.testing.expectEqualStrings("symbol-method", kindIcon(.Method).theme_icon.id);
}
