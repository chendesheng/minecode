// Port of
// `src/vs/editor/contrib/stickyScroll/browser/stickyScrollWidget.ts`.
//
// Terminal adaptation: upstream is an absolutely positioned DOM overlay whose
// line spans are repositioned from the scroll state. The terminal overlay is
// rebuilt with the surrounding `ui.Document` every frame, so `build` paints the
// rows from the cached state instead of retaining DOM nodes. Row heights are
// whole cells (the editor has one cell per view line), and there is no CSS
// border/shadow; the widget spans the editor width minus the scrollbar and is
// anchored top-left (upstream's TOP_CENTER plus a cancelled right offset).

const std = @import("std");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

const editorBrowser = @import("../../../browser/editorBrowser.zig");
const viewLine_mod = @import("../../../browser/viewParts/viewLines/viewLine.zig");
const viewLineOptions_mod = @import("../../../browser/viewParts/viewLines/viewLineOptions.zig");
const viewport_data = @import("../../../common/viewLayout/viewLinesViewportData.zig");
const view_model_mod = @import("../../../common/viewModel.zig");
const view_context_mod = @import("../../../common/viewModel/viewContext.zig");
const editor_options = @import("../../../common/config/editorOptions.zig");
const Position = @import("../../../common/core/position.zig").Position;
const folding_model_mod = @import("../../folding/browser/foldingModel.zig");

const ViewLine = viewLine_mod.ViewLine;
const view_line_renderer = @import("../../../common/viewLayout/viewLineRenderer.zig");
const ViewLineOptions = viewLineOptions_mod.ViewLineOptions;
const ViewportData = viewport_data.ViewportData;
const IViewModel = view_model_mod.IViewModel;
const ViewContext = view_context_mod.ViewContext;
const EditorStickyScrollOptions = editor_options.EditorStickyScrollOptions;
const InternalEditorRenderLineNumbersOptions = editor_options.InternalEditorRenderLineNumbersOptions;
const ShowFoldingControls = editor_options.ShowFoldingControls;
const FoldingModel = folding_model_mod.FoldingModel;

/// Port of `StickyScrollWidgetState`.
pub const StickyScrollWidgetState = struct {
    allocator: Allocator,
    start_line_numbers: []usize,
    end_line_numbers: []usize,
    last_line_relative_position: isize,
    show_end_for_line: ?usize,

    pub fn init(
        allocator: Allocator,
        start_line_numbers: []const usize,
        end_line_numbers: []const usize,
        last_line_relative_position: isize,
        show_end_for_line: ?usize,
    ) !StickyScrollWidgetState {
        const starts = try allocator.dupe(usize, start_line_numbers);
        errdefer allocator.free(starts);
        const ends = try allocator.dupe(usize, end_line_numbers);
        errdefer allocator.free(ends);
        return .{
            .allocator = allocator,
            .start_line_numbers = starts,
            .end_line_numbers = ends,
            .last_line_relative_position = last_line_relative_position,
            .show_end_for_line = show_end_for_line,
        };
    }

    pub fn deinit(self: *StickyScrollWidgetState) void {
        self.allocator.free(self.start_line_numbers);
        self.allocator.free(self.end_line_numbers);
        self.start_line_numbers = &.{};
        self.end_line_numbers = &.{};
    }

    pub fn equals(self: *const StickyScrollWidgetState, other: ?*const StickyScrollWidgetState) bool {
        const value = other orelse return false;
        return self.last_line_relative_position == value.last_line_relative_position and
            self.show_end_for_line == value.show_end_for_line and
            std.mem.eql(usize, self.start_line_numbers, value.start_line_numbers) and
            std.mem.eql(usize, self.end_line_numbers, value.end_line_numbers);
    }

    pub fn isEmpty(self: *const StickyScrollWidgetState) bool {
        return self.start_line_numbers.len == 0;
    }
};

/// Terminal colors resolved from the active theme by the host.
pub const Colors = struct {
    background: ui.Color,
    gutter_background: ui.Color,
    hover_background: ui.Color,
    line_number: ui.Color,
    border: ?ui.Color = null,
    shadow: ?ui.Color = null,
    fold_collapsed: []const u8 = icon_presentation.disclosureIcon(false).fallback,
    fold_expanded: []const u8 = icon_presentation.disclosureIcon(true).fallback,
};

/// The view-facing operations the widget needs. The contribution adapter in
/// `stickyScrollHost.zig` supplies the editor/view model and callbacks for
/// terminal painting, focus and invalidation.
/// The widget identifies the clicked rendered row; controller policy
/// (navigation, modifiers and folding) is owned by StickyScrollController.
pub const StickyClick = struct {
    model_line: usize,
    position: ?Position,
    end_line: usize,
    folding_icon: bool,
    mods: ui.Modifiers,
    button: ui.MouseButton,
};

pub const Host = struct {
    context: *anyopaque,

    view_context: *const fn (context: *anyopaque) *ViewContext,
    view_model: *const fn (context: *anyopaque) IViewModel,
    view_line_options: *const fn (context: *anyopaque) ViewLineOptions,
    style_fn: ViewLine.PartStyleFn,
    decoration_bits_fn: ?*const fn (classes: []const u8) u32 = null,
    line_numbers: *const fn (context: *anyopaque) InternalEditorRenderLineNumbersOptions,
    cursor_model_line: *const fn (context: *anyopaque) usize,
    folding_model: *const fn (context: *anyopaque) ?*FoldingModel,
    options: *const fn (context: *anyopaque) EditorStickyScrollOptions,
    colors: *const fn (context: *anyopaque) Colors,
    gutter_width: *const fn (context: *anyopaque) usize,
    fold_cell_column: *const fn (context: *anyopaque) usize,
    show_folding_controls: *const fn (context: *anyopaque) ShowFoldingControls,
    view_line_count: *const fn (context: *anyopaque) usize,
    position_at_cell: *const fn (context: *anyopaque, model_line: usize, offset: usize) ?Position,
    view_line_for_model_line: *const fn (context: *anyopaque, model_line: usize) usize,
    is_model_line_visible: *const fn (context: *anyopaque, model_line: usize) bool,
    available_width: *const fn (context: *anyopaque, cols: usize) usize,
    /// Current horizontal scroll offset of the editor, in cells.
    scroll_left: *const fn (context: *anyopaque) usize,

    request_frame: *const fn (context: *anyopaque) void,
    remove_widget: *const fn (context: *anyopaque) void,
    on_sticky_click: *const fn (context: *anyopaque, click: StickyClick) void,
    reveal_position: *const fn (context: *anyopaque, position: Position) void,
    reveal_line_centered: *const fn (context: *anyopaque, line: usize) void,
    toggle_fold: *const fn (context: *anyopaque, model_line: usize) void,
    focus_editor: *const fn (context: *anyopaque) void,
    set_show_end_for_line: *const fn (context: *anyopaque, index: ?usize) void,
    focus_next: *const fn (context: *anyopaque) void,
    focus_previous: *const fn (context: *anyopaque) void,
    go_to_focused: *const fn (context: *anyopaque) void,
    select_editor: *const fn (context: *anyopaque) void,
    /// Opens the sticky-scroll context menu at widget-relative cell coords.
    show_context_menu: ?*const fn (context: *anyopaque, x: usize, y: usize) void = null,
    /// Ctrl/Cmd-click go-to-definition at a model position.
    go_to_definition: ?*const fn (context: *anyopaque, position: Position) void = null,
    /// Whether the position has definitions (drives the candidate underline).
    has_definition: ?*const fn (context: *anyopaque, position: Position) bool = null,
};

/// Port of the terminal-visible surface of `StickyScrollWidget`.
pub const StickyScrollWidget = struct {
    allocator: Allocator,
    host: ?Host,
    state: ?*const StickyScrollWidgetState = null,
    folding_model: ?*FoldingModel = null,
    line_numbers: std.ArrayList(usize),
    end_lines: std.ArrayList(usize),
    height_cells: usize = 0,
    width_cells: usize = 0,
    last_line_relative_position: isize = 0,
    focused: bool = false,
    focused_index: ?usize = null,
    hovered_index: ?usize = null,
    candidate_index: ?usize = null,
    root_node: ?*ui.Node = null,
    focus_node_value: ?*ui.Node = null,

    rendered_rows: std.ArrayList(RenderedStickyLine) = .empty,
    rendered_geometry: ?RenderGeometry = null,
    rendered_height: usize = 0,
    rendered_relative_position: isize = 0,
    gutter_background_node: ?*ui.Node = null,
    rebuild_from_index: ?usize = null,

    const RenderedStickyLine = struct {
        line_number: usize,
        node: *ui.Node,
        folded: ?bool,
    };

    const RenderGeometry = struct {
        width: usize,
        gutter: usize,
        fold_column: usize,
        scroll_left: usize,
        colors: Colors,
        cursor_line: usize,
        focused_index: ?usize,
        hovered_index: ?usize,
    };

    pub fn invalidateRowsFrom(self: *StickyScrollWidget, index: usize) void {
        self.rebuild_from_index = if (self.rebuild_from_index) |current| @min(current, index) else index;
    }

    pub fn init(allocator: Allocator, host: ?Host) !*StickyScrollWidget {
        const self = try allocator.create(StickyScrollWidget);
        self.* = .{
            .allocator = allocator,
            .host = host,
            .line_numbers = .empty,
            .end_lines = .empty,
        };
        return self;
    }

    pub fn deinit(self: *StickyScrollWidget) void {
        self.line_numbers.deinit(self.allocator);
        self.end_lines.deinit(self.allocator);
        self.rendered_rows.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn interface(self: *StickyScrollWidget) editorBrowser.IOverlayWidget {
        return .{
            .context = self,
            .get_id = getId,
            .get_position = getPosition,
            .width = width,
            .height = height,
            .build = buildInterface,
            .update = updateInterface,
            .on_before_node_removed = beforeNodeRemoved,
            .focus_node = focusNode,
            .is_focused = isFocused,
            .get_stack_ordinal = getStackOrdinal,
        };
    }

    /// Upstream StickyScrollWidget paints at stack ordinal 10 so it stacks
    /// above other top-left overlays.
    fn getStackOrdinal(_: *anyopaque) ?i32 {
        return 10;
    }

    fn getId(_: *anyopaque) []const u8 {
        return "editor.contrib.stickyScrollWidget";
    }

    fn getPosition(_: *anyopaque) editorBrowser.OverlayWidgetPositionPreference {
        return .top_left_corner;
    }

    fn width(context: *anyopaque, cols: usize) usize {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context));
        self.width_cells = self.host.?.available_width(self.host.?.context, cols);
        return self.width_cells;
    }

    fn height(context: *anyopaque) usize {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context));
        return self.height_cells;
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context));
        return self.focus_node_value;
    }

    fn isFocused(context: *anyopaque) bool {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context));
        return self.focused;
    }

    fn buildInterface(context: *anyopaque, doc: *ui.Document) anyerror!*ui.Node {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context));
        return self.build(doc);
    }

    /// Recompute the displayed line numbers from the controller state.
    pub fn setState(
        self: *StickyScrollWidget,
        state: ?*const StickyScrollWidgetState,
        folding_model: ?*FoldingModel,
        rebuild_from_index: ?usize,
    ) void {
        if (rebuild_from_index) |index| self.invalidateRowsFrom(index);
        self.state = state;
        self.folding_model = folding_model;
        self.line_numbers.clearRetainingCapacity();
        self.end_lines.clearRetainingCapacity();
        self.last_line_relative_position = if (state) |value| value.last_line_relative_position else 0;

        if (state) |value| {
            for (value.start_line_numbers, 0..) |start_line, index| {
                var line = start_line;
                if (value.show_end_for_line) |show_index| {
                    if (show_index == index and index < value.end_line_numbers.len) {
                        line = value.end_line_numbers[index];
                    }
                }
                if (!self.host.?.is_model_line_visible(self.host.?.context, line)) continue;
                self.line_numbers.append(self.allocator, line) catch break;
                const end_line = if (index < value.end_line_numbers.len)
                    value.end_line_numbers[index]
                else
                    line;
                self.end_lines.append(self.allocator, end_line) catch break;
            }
        }

        const hidden_rows = if (self.last_line_relative_position < 0) @abs(self.last_line_relative_position) else 0;
        self.height_cells = self.line_numbers.items.len -| hidden_rows;
    }

    pub fn lineNumbers(self: *const StickyScrollWidget) []const usize {
        return self.line_numbers.items;
    }

    pub fn lineNumberCount(self: *const StickyScrollWidget) usize {
        return self.line_numbers.items.len;
    }

    pub fn getLineNumberAt(self: *const StickyScrollWidget, index: usize) ?usize {
        if (index >= self.line_numbers.items.len) return null;
        return self.line_numbers.items[index];
    }

    pub fn getEndLineAt(self: *const StickyScrollWidget, index: usize) ?usize {
        if (index >= self.end_lines.items.len) return null;
        return self.end_lines.items[index];
    }

    pub fn focusLineWithIndex(self: *StickyScrollWidget, index: usize) void {
        if (self.line_numbers.items.len == 0) {
            self.focused_index = null;
            return;
        }
        self.focused_index = @min(index, self.line_numbers.items.len - 1);
        self.host.?.request_frame(self.host.?.context);
    }

    pub fn focus(self: *StickyScrollWidget) void {
        if (self.line_numbers.items.len == 0) return;
        self.focused = true;
        self.focused_index = self.line_numbers.items.len - 1;
        self.host.?.request_frame(self.host.?.context);
    }

    pub fn clearFocus(self: *StickyScrollWidget) void {
        self.focused = false;
        self.focused_index = null;
        self.host.?.request_frame(self.host.?.context);
    }

    fn beforeNodeRemoved(context: *anyopaque, _: bool) void {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context));
        self.resetRenderedRows();
    }

    pub fn resetRenderedRows(self: *StickyScrollWidget) void {
        self.rendered_rows.clearRetainingCapacity();
        self.rendered_geometry = null;
        self.root_node = null;
        self.gutter_background_node = null;
        self.focus_node_value = null;
    }

    fn updateInterface(context: *anyopaque, doc: *ui.Document, root: *ui.Node) !bool {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context));
        return self.renderRoot(doc, root);
    }

    fn build(self: *StickyScrollWidget, doc: *ui.Document) !*ui.Node {
        const root = try doc.createElement(.div);
        root.setFocusable(true);
        try root.setTabIndex(-1);
        self.root_node = root;
        self.focus_node_value = root;
        self.rendered_geometry = null;
        self.rendered_rows.clearRetainingCapacity();
        const gutter_bg = try doc.createElement(.div);
        _ = try root.appendChild(gutter_bg);
        self.gutter_background_node = gutter_bg;
        _ = try root.addEventListener(.{
            .context = self,
            .key_down = onKeyDown,
            .blur = onBlur,
            .focus = onFocus,
        });
        _ = try self.renderRoot(doc, root);
        return root;
    }

    /// Port of _findIndexToRebuildFrom and _renderRootNode. Keep the
    /// existing prefix as rendered rows; only the changed suffix is replaced.
    fn renderRoot(self: *StickyScrollWidget, doc: *ui.Document, root: *ui.Node) !bool {
        const host = self.host.?;
        const ctx = host.context;
        const options = host.options(ctx);
        const geometry = RenderGeometry{
            .width = self.width_cells,
            .gutter = @min(host.gutter_width(ctx), self.width_cells),
            .fold_column = @min(host.fold_cell_column(ctx), self.width_cells),
            .scroll_left = if (options.scroll_with_editor) host.scroll_left(ctx) else 0,
            .colors = host.colors(ctx),
            .cursor_line = if (host.line_numbers(ctx).render_type == .Relative) host.cursor_model_line(ctx) else 0,
            .focused_index = if (self.focused) self.focused_index else null,
            .hovered_index = self.hovered_index,
        };
        var rebuild = self.rebuild_from_index orelse self.line_numbers.items.len;
        self.rebuild_from_index = null;
        if (self.rendered_geometry) |previous| {
            if (previous.width != geometry.width or previous.gutter != geometry.gutter or previous.fold_column != geometry.fold_column or
                previous.scroll_left != geometry.scroll_left or !std.meta.eql(previous.colors, geometry.colors) or previous.cursor_line != geometry.cursor_line)
            {
                rebuild = 0;
            } else {
                if (previous.focused_index != geometry.focused_index) {
                    if (previous.focused_index) |index| rebuild = @min(rebuild, index);
                    if (geometry.focused_index) |index| rebuild = @min(rebuild, index);
                }
                if (previous.hovered_index != geometry.hovered_index) {
                    if (previous.hovered_index) |index| rebuild = @min(rebuild, index);
                    if (geometry.hovered_index) |index| rebuild = @min(rebuild, index);
                }
            }
        } else rebuild = 0;
        const row_count = if (options.enabled) self.line_numbers.items.len else 0;
        rebuild = @min(rebuild, @min(row_count, self.rendered_rows.items.len));
        for (self.rendered_rows.items[0..rebuild], 0..) |row, index| {
            const current_fold = if (self.foldingIcon(self.line_numbers.items[index], self.hovered_index == index)) |icon| icon.collapsed else null;
            if (row.line_number != self.line_numbers.items[index] or row.folded != current_fold) {
                rebuild = index;
                break;
            }
        }
        const geometry_changed = self.rendered_geometry == null or !std.meta.eql(self.rendered_geometry.?, geometry);
        const positions_changed = self.rendered_height != self.height_cells or self.rendered_relative_position != self.last_line_relative_position;
        const rows_changed = rebuild != row_count or rebuild != self.rendered_rows.items.len;
        if (!geometry_changed and !positions_changed and !rows_changed) return false;

        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(geometry.width) },
            .height = .{ .cells = @floatFromInt(self.height_cells) },
            .overflow = .hidden,
            .background = geometry.colors.background,
            .white_space = .pre,
            .border = if (geometry.colors.border != null) .{ .bottom = 1 } else .{},
            .border_color = geometry.colors.border,
            .border_style = .single,
        });
        if (self.gutter_background_node) |gutter_bg| try gutter_bg.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(geometry.gutter) },
            .height = .{ .cells = @floatFromInt(self.height_cells) },
            .background = geometry.colors.gutter_background,
        });

        for (self.rendered_rows.items[rebuild..]) |row| row.node.remove();
        self.rendered_rows.shrinkRetainingCapacity(rebuild);
        try self.rendered_rows.ensureTotalCapacity(self.allocator, row_count);
        for (rebuild..row_count) |index| {
            const node = try self.paintRow(doc, root, index, row_count, geometry.gutter, geometry.fold_column, geometry.width -| geometry.gutter, geometry.colors);
            const line_number = self.line_numbers.items[index];
            self.rendered_rows.appendAssumeCapacity(.{
                .line_number = line_number,
                .node = node,
                .folded = if (self.foldingIcon(line_number, self.hovered_index == index)) |icon| icon.collapsed else null,
            });
        }

        // _updatePosition is independent of content: the last sticky line
        // can slide upwards as its scope leaves the viewport.
        for (self.rendered_rows.items, 0..) |row, index| {
            var style = row.node.style();
            const top = @as(isize, @intCast(index)) + if (index + 1 == row_count) self.last_line_relative_position else 0;
            style.top = .{ .cells = @floatFromInt(top) };
            try row.node.setStyle(style);
        }
        // The terminal has no CSS z-index: keep the last sliding row behind
        // earlier rows by placing it first, otherwise preserve natural order.
        if (row_count > 0) {
            if (self.last_line_relative_position < 0 and row_count > 1) {
                _ = try root.appendChild(self.rendered_rows.items[row_count - 1].node);
                for (self.rendered_rows.items[0 .. row_count - 1]) |row| _ = try root.appendChild(row.node);
            } else {
                for (self.rendered_rows.items) |row| _ = try root.appendChild(row.node);
            }
        }
        self.focus_node_value = if (row_count == 0) null else root;
        self.rendered_geometry = geometry;
        self.rendered_height = self.height_cells;
        self.rendered_relative_position = self.last_line_relative_position;
        return true;
    }

    fn paintRow(
        self: *StickyScrollWidget,
        doc: *ui.Document,
        root: *ui.Node,
        index: usize,
        row_count: usize,
        gutter: usize,
        fold_column: usize,
        content_width: usize,
        colors: Colors,
    ) !*ui.Node {
        const model_line = self.line_numbers.items[index];
        var top: isize = @intCast(index);
        if (index + 1 == row_count and self.last_line_relative_position != 0) {
            top += self.last_line_relative_position;
        }
        const row_top = top;
        const is_focused = self.focused and self.focused_index == index;
        const is_hovered = self.hovered_index == index;
        const is_candidate = self.candidate_index == index;
        const is_highlighted = is_focused or is_hovered;
        const background = if (is_highlighted) colors.hover_background else colors.background;

        const row = try doc.createElement(.div);
        try row.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = @floatFromInt(row_top) },
            .width = .{ .percent = 100 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .background = if (is_highlighted) colors.hover_background else null,
            .pointer = .pointer,
        });

        if (gutter > 0) {
            var number_buf: [32]u8 = undefined;
            const number = self.lineNumberText(model_line, &number_buf);
            if (number.len > 0 and fold_column > 0) {
                const number_node = try doc.createElement(.div);
                try number_node.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = 0 },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(fold_column) },
                    .height = .{ .cells = 1 },
                    .text_align = .right,
                    .white_space = .pre,
                });
                const number_text = try doc.createText(number);
                try number_text.setStyle(.{
                    .color = colors.line_number,
                    .bold = is_focused,
                });
                _ = try number_node.appendChild(number_text);
                _ = try row.appendChild(number_node);
            }

            if (self.foldingIcon(model_line, is_hovered)) |icon| {
                const icon_node = try doc.createElement(.div);
                try icon_node.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(fold_column) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = 1 },
                    .height = .{ .cells = 1 },
                });
                const glyph = try doc.createText(if (icon.collapsed) colors.fold_collapsed else colors.fold_expanded);
                try glyph.setStyle(.{ .color = colors.line_number });
                _ = try icon_node.appendChild(glyph);
                _ = try row.appendChild(icon_node);
            }
        }

        if (content_width > 0) {
            const host = self.host.?;
            const scroll_left = if (host.options(host.context).scroll_with_editor)
                host.scroll_left(host.context)
            else
                0;
            if (scroll_left == 0) {
                const content = try self.paintContent(doc, model_line, gutter, content_width, background, is_candidate);
                if (content) |node| _ = try row.appendChild(node);
            } else {
                // Upstream shifts the sticky lines layer by `-scrollLeft`
                // (`updateScrollLeftPosition`); the gutter stays fixed.
                const clip = try doc.createElement(.div);
                try clip.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatFromInt(gutter) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(content_width) },
                    .height = .{ .cells = 1 },
                    .overflow = .hidden,
                });
                const layer = try doc.createElement(.div);
                try layer.setStyle(.{
                    .position = .absolute,
                    .left = .{ .cells = @floatCast(-@as(f64, @floatFromInt(scroll_left))) },
                    .top = .{ .cells = 0 },
                    .width = .{ .cells = @floatFromInt(content_width + scroll_left) },
                    .height = .{ .cells = 1 },
                });
                const content = try self.paintContent(doc, model_line, 0, content_width + scroll_left, background, is_candidate);
                if (content) |node| _ = try layer.appendChild(node);
                _ = try clip.appendChild(layer);
                _ = try row.appendChild(clip);
            }
        }

        // Upstream STICKY_INDEX_ATTR identifies the rendered row, even
        // when its last line is shifted and overlaps another sticky line.
        var index_buffer: [32]u8 = undefined;
        try row.setAttribute("data-sticky-index", try std.fmt.bufPrint(&index_buffer, "{d}", .{index}));
        _ = try row.addEventListener(.{
            .context = self,
            .mouse_down = onRowMouseDown,
            .click = onRowClick,
            .mouse_move = onRowMouseMove,
        });
        _ = try root.appendChild(row);
        return row;
    }

    fn paintContent(
        self: *StickyScrollWidget,
        doc: *ui.Document,
        model_line: usize,
        left: usize,
        content_width: usize,
        background: ui.Color,
        underline: bool,
    ) !?*ui.Node {
        const host = self.host.?;
        const ctx = host.context;
        const view_line = host.view_line_for_model_line(ctx, model_line);
        if (view_line == 0 or view_line > host.view_line_count(ctx)) return null;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        const view_model = host.view_model(ctx);
        var offsets = [_]f64{0};
        const partial = view_model_mod.IPartialViewLinesViewportData{
            .bigNumbersDelta = 0,
            .startLineNumber = view_line,
            .endLineNumber = view_line,
            .relativeVerticalOffset = &offsets,
            .centeredLineNumber = view_line,
            .completelyVisibleStartLineNumber = view_line,
            .completelyVisibleEndLineNumber = view_line,
            .lineHeight = 1,
        };
        var viewport = ViewportData.init(&.{}, partial, &.{}, view_model);

        const line_options = host.view_line_options(ctx);
        var line = ViewLine.init(allocator, host.view_context(ctx), line_options);
        defer line.deinit(allocator);
        _ = line.renderLine(view_line, 0, 1, &viewport, null);
        if (line.getRenderedViewLine() == null) return null;

        const flags = try allocator.alloc(u32, content_width);
        @memset(flags, 0);
        const Style = struct {
            base: ViewLine.PartStyleFn,
            arena: *std.heap.ArenaAllocator,
            underline: bool,
            fn apply(context: ?*anyopaque, part: view_line_renderer.RenderedPart, flag: u32) anyerror!*const ui.style.PaintStyle {
                const adapter: *@This() = @ptrCast(@alignCast(context.?));
                const style = try adapter.base.apply(adapter.base.context, part, flag);
                if (!adapter.underline or style.underline orelse false) return style;
                const copy = try adapter.arena.allocator().create(ui.style.PaintStyle);
                copy.* = style.*;
                copy.underline = true;
                return copy;
            }
        };
        var style = Style{ .base = host.style_fn, .arena = &arena, .underline = underline };
        const content = try line.paint(doc, .{
            .left_cells = left,
            .top_cells = 0,
            .width_cells = content_width,
            .height_cells = 1,
            .background = background,
            .flags = flags,
            .decoration_bits_fn = host.decoration_bits_fn,
        }, .{ .context = &style, .apply = Style.apply });
        try content.setAttribute("data-sticky-content", "true");
        return content;
    }

    const FoldingIcon = struct { collapsed: bool };

    fn foldingIcon(self: *StickyScrollWidget, model_line: usize, is_hovered: bool) ?FoldingIcon {
        const controls = self.host.?.show_folding_controls(self.host.?.context);
        if (controls == .never) return null;
        const folding = self.folding_model orelse return null;
        const regions = if (folding.regions) |*value| value else return null;
        const region_index = (regions.findRange(model_line) catch null) orelse return null;
        if (regions.getStartLineNumber(region_index) != model_line) return null;
        const collapsed = regions.isCollapsed(region_index);
        // Upstream `mouseover` hides expanded controls until the pointer is on
        // the gutter; collapsed controls stay visible.
        if (controls == .mouseover and !collapsed and !is_hovered) return null;
        return .{ .collapsed = collapsed };
    }

    fn lineNumberText(self: *StickyScrollWidget, model_line: usize, buffer: []u8) []const u8 {
        const options = self.host.?.line_numbers(self.host.?.context);
        return switch (options.render_type) {
            .On => std.fmt.bufPrint(buffer, "{d}", .{model_line}) catch "",
            .Off => "",
            .Relative => blk: {
                const cursor = self.host.?.cursor_model_line(self.host.?.context);
                const distance = if (model_line > cursor) model_line - cursor else cursor - model_line;
                break :blk std.fmt.bufPrint(buffer, "{d}", .{distance}) catch "";
            },
            .Interval => if (model_line % 10 == 0)
                std.fmt.bufPrint(buffer, "{d}", .{model_line}) catch ""
            else
                "",
            .Custom => "",
        };
    }

    /// Port of getLineIndexFromChildDomNode: the row listener receives
    /// the actual rendered sticky row, rather than recomputing its identity
    /// from the mutable viewport geometry.
    fn rowIndex(self: *const StickyScrollWidget, node: *const ui.Node) ?usize {
        const value = node.getAttribute("data-sticky-index") orelse return null;
        const index = std.fmt.parseInt(usize, value, 10) catch return null;
        return if (index < self.line_numbers.items.len) index else null;
    }

    fn onFocus(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context orelse return));
        self.focused = true;
    }

    fn onBlur(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context orelse return));
        self.focused = false;
        self.focused_index = null;
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context orelse return));
        switch (event.key) {
            .down => {
                self.host.?.focus_next(self.host.?.context);
                event.preventDefault();
            },
            .up => {
                self.host.?.focus_previous(self.host.?.context);
                event.preventDefault();
            },
            .enter => {
                self.host.?.go_to_focused(self.host.?.context);
                event.preventDefault();
            },
            .escape => {
                self.host.?.select_editor(self.host.?.context);
                event.preventDefault();
            },
            else => {},
        }
    }

    fn onRowMouseDown(context: ?*anyopaque, event: *ui.MouseEvent) void {
        // The overlay owns the press, but navigation occurs on CLICK just
        // as in StickyScrollController._registerMouseListeners. Revealing
        // on mouse-down changes the hit target before mouse-up.
        if (event.button == .right) {
            if (context) |value| {
                const self: *StickyScrollWidget = @ptrCast(@alignCast(value));
                if (self.host.?.show_context_menu) |show| show(self.host.?.context, event.x, event.y);
            }
            event.preventDefault();
            event.stopPropagation();
            return;
        }
        if (event.button != .left) return;
        event.preventDefault();
        event.stopPropagation();
    }

    /// Upstream getEditorPositionFromNode maps a rendered span's start to
    /// a model column. Terminal text runs have cell rects instead of browser
    /// spans; the content root's rect includes horizontal editor scrolling.
    fn getEditorPositionFromNode(self: *StickyScrollWidget, node: ?*ui.Node, row: *ui.Node, model_line: usize) ?Position {
        const target = node orelse return null;
        var current: ?*ui.Node = target;
        while (current) |candidate| : (current = candidate.parent) {
            if (candidate == row) break;
            if (candidate.getAttribute("data-sticky-content") != null) {
                if (target.kind() == .text) {
                    const offset = @max(0, target.boundingRect().floatX() - candidate.boundingRect().floatX());
                    return self.host.?.position_at_cell(self.host.?.context, model_line, @intFromFloat(@round(offset))) orelse Position.init(model_line, 1);
                }
                return Position.init(model_line, 1);
            }
        }
        return null;
    }

    fn onRowClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context orelse return));
        const row = event.current_target orelse return;
        const index = self.rowIndex(row) orelse return;
        const rect = row.parent.?.boundingRect();
        const model_line = self.line_numbers.items[index];
        const host = self.host.?;
        const fold_column = host.fold_cell_column(host.context);
        event.preventDefault();
        event.stopPropagation();
        const position = self.getEditorPositionFromNode(event.target, row, model_line);
        const folding_icon = event.x -| rect.x.snap() == fold_column and self.foldingIcon(model_line, true) != null;
        host.on_sticky_click(host.context, .{
            .model_line = model_line,
            .position = position,
            .end_line = self.end_lines.items[index],
            .folding_icon = folding_icon,
            .mods = event.mods,
            .button = event.button,
        });
    }

    fn onRowMouseMove(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *StickyScrollWidget = @ptrCast(@alignCast(context orelse return));
        const index = self.rowIndex(event.current_target orelse return) orelse return;
        var changed = false;
        if (self.hovered_index != index) {
            self.hovered_index = index;
            changed = true;
        }
        var candidate: ?usize = null;
        if (event.mods.ctrl) if (self.host.?.has_definition) |has_definition| {
            var row: ?*ui.Node = event.current_target;
            while (row) |node| : (row = node.parent) {
                if (self.rowIndex(node) != null) break;
            }
            if (row) |row_node| {
                const model_line = self.line_numbers.items[index];
                if (self.getEditorPositionFromNode(event.current_target, row_node, model_line)) |position| {
                    if (has_definition(self.host.?.context, position)) candidate = index;
                }
            }
        };
        if (self.candidate_index != candidate) {
            self.candidate_index = candidate;
            changed = true;
        }
        if (changed) self.host.?.request_frame(self.host.?.context);
        // Shift-hover previews the line after the scope, like upstream's
        // mouse-move/key-up handling. Terminals report no key-up, so moving
        // without shift clears the preview again.
        self.host.?.set_show_end_for_line(
            self.host.?.context,
            if (event.mods.shift) index else null,
        );
    }
};

const testing = std.testing;

test "StickyScrollWidgetState compares all upstream fields" {
    const allocator = testing.allocator;
    var first = try StickyScrollWidgetState.init(allocator, &.{ 1, 2 }, &.{ 3, 4 }, 0, null);
    defer first.deinit();
    var second = try StickyScrollWidgetState.init(allocator, &.{ 1, 2 }, &.{ 3, 4 }, 0, null);
    defer second.deinit();
    try testing.expect(first.equals(&second));

    var third = try StickyScrollWidgetState.init(allocator, &.{ 1, 2 }, &.{ 3, 4 }, 0, 1);
    defer third.deinit();
    try testing.expect(!first.equals(&third));
}

test "sticky scroll right-click opens the host context menu" {
    const Probe = struct {
        calls: usize = 0,
        fn show(context: *anyopaque, x: usize, y: usize) void {
            _ = x;
            _ = y;
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
    };
    var probe = Probe{};
    var host: Host = undefined;
    host.context = &probe;
    host.show_context_menu = Probe.show;
    const widget = try StickyScrollWidget.init(std.testing.allocator, host);
    defer widget.deinit();
    var event: ui.MouseEvent = .{ .kind = .down, .button = .right, .x = 2, .y = 1 };
    StickyScrollWidget.onRowMouseDown(widget, &event);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(event.default_prevented);
}
