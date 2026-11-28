// Port of the terminal subset of
// `src/vs/editor/browser/viewParts/viewLines/viewLines.ts`.
//
// Terminal adaptation: upstream is a DOM view part that measures rendered
// spans; the terminal version renders the visible line window into a
// `StringBuilder` (`renderText`) and implements `IViewLines` with cell-column
// ranges derived from the retained rendered lines instead of DOM reading. The
// TUI creates one empty positioned line node per visible line for hit testing;
// the text is painted from the retained `ViewLine` runs. The viewport inputs
// that parts query between frames (view model + visible range) are stored by value, so a
// caller's stack `ViewportData` is never dereferenced after it returns. The
// reveal, sticky-scroll, GPU and line-width bookkeeping are browser/layout
// concerns and are not ported here.
const std = @import("std");
const ui = @import("ui");
const Allocator = std.mem.Allocator;

const view_part = @import("../../view/viewPart.zig");
const rendering_context = @import("../../view/renderingContext.zig");
const view_layer = @import("../../view/viewLayer.zig");
const view_context = @import("../../../common/viewModel/viewContext.zig");
const view_events = @import("../../../common/viewEvents.zig");
const view_event_handler = @import("../../../common/viewEventHandler.zig");
const viewport_data = @import("../../../common/viewLayout/viewLinesViewportData.zig");
const view_line = @import("./viewLine.zig");
const view_line_options = @import("./viewLineOptions.zig");
const StringBuilder = @import("../../../common/core/stringBuilder.zig").StringBuilder;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;

const ViewPart = view_part.ViewPart;
const RenderingContext = rendering_context.RenderingContext;
const RestrictedRenderingContext = rendering_context.RestrictedRenderingContext;
const ViewContext = view_context.ViewContext;
const EventHandlerCallbacks = view_event_handler.EventHandlerCallbacks;
const ViewportData = viewport_data.ViewportData;
const ViewLine = view_line.ViewLine;
const ViewLineOptions = view_line_options.ViewLineOptions;
const LineVisibleRanges = rendering_context.LineVisibleRanges;
const HorizontalRange = rendering_context.HorizontalRange;
const HorizontalPosition = rendering_context.HorizontalPosition;
const IViewLines = rendering_context.IViewLines;
const IViewModel = @import("../../../common/viewModel.zig").IViewModel;

/// Port of `ViewLines` (terminal rendering subset).
pub const ViewLines = struct {
    base: ViewPart,
    allocator: Allocator,
    context: *ViewContext,
    view_line_options: ViewLineOptions,
    line_factory: LineFactory,
    visible_lines: view_layer.VisibleLinesCollection(ViewLine),
    /// The retained DOM root for the visible line elements (set by the
    /// terminal view) and the host callback run when a line leaves the window.
    dom_doc: ?*ui.Document = null,
    dom_root: ?*ui.Node = null,
    dispose_context: ?*anyopaque = null,
    dispose_fn: ?*const fn (context: *anyopaque, line: *ViewLine) void = null,
    /// The view model and visible range of the last render pass, kept by value
    /// so `visibleRangeForPosition` never dereferences a caller's stack
    /// `ViewportData` after it returns (upstream keeps `_lastRenderData`).
    last_view_model: ?IViewModel = null,
    last_visible_range: Range = Range.init(1, 1, 1, 1),
    max_line_width: f64 = 0,
    scratch: std.heap.ArenaAllocator,

    const LineFactory = struct {
        allocator: Allocator,
        context: *ViewContext,
        options: ViewLineOptions,

        fn create(pointer: *anyopaque) anyerror!ViewLine {
            const self: *LineFactory = @ptrCast(@alignCast(pointer));
            return ViewLine.init(self.allocator, self.context, self.options);
        }
    };

    pub fn init(self: *ViewLines, allocator: Allocator, context: *ViewContext) void {
        self.* = .{
            .base = undefined,
            .allocator = allocator,
            .context = context,
            .view_line_options = ViewLineOptions.init(context.configuration, context.theme.getType()),
            .line_factory = undefined,
            .visible_lines = undefined,
            .scratch = std.heap.ArenaAllocator.init(allocator),
        };
        self.line_factory = .{
            .allocator = allocator,
            .context = context,
            .options = self.view_line_options,
        };
        self.visible_lines = view_layer.VisibleLinesCollection(ViewLine).init(
            allocator,
            context.view_layout,
            .{ .context = &self.line_factory, .create = LineFactory.create },
        );
        self.base.initWithHandlerContext(context, self, callbacks(), prepareRenderCallback, renderCallback);
    }

    /// Upstream `ViewLines` is a `ViewPart`; its render dirty bit lives on the
    /// view part handler.
    pub fn shouldRender(self: *const ViewLines) bool {
        return self.base.handler.shouldRender();
    }

    pub fn forceShouldRender(self: *ViewLines) void {
        self.base.handler.forceShouldRender();
    }

    pub fn onDidRender(self: *ViewLines) void {
        self.base.handler.onDidRender();
    }

    pub fn deinit(self: *ViewLines) void {
        self.base.deinit();
        _ = self.visible_lines.onFlushed(&.{});
        self.visible_lines.deinit();
        self.scratch.deinit();
    }

    // --- begin view event handlers

    fn onConfigurationChanged(context: *anyopaque, event: *const view_events.ViewConfigurationChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        _ = self.visible_lines.onConfigurationChanged(event);
        _ = self.updateOptions();
        return true;
    }

    fn onCursorStateChanged(context: *anyopaque, _: *const view_events.ViewCursorStateChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        var should_render = false;
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (end >= start) {
            var line_number = start;
            while (line_number <= end) : (line_number += 1) {
                should_render = self.visible_lines.getVisibleLine(line_number).onSelectionChanged() or should_render;
            }
        }
        return should_render;
    }

    fn onDecorationsChanged(context: *anyopaque, _: *const view_events.ViewDecorationsChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (end >= start) {
            var line_number = start;
            while (line_number <= end) : (line_number += 1) {
                self.visible_lines.getVisibleLine(line_number).onDecorationsChanged();
            }
        }
        return true;
    }

    fn onFlushed(context: *anyopaque, event: *const view_events.ViewFlushedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visible_lines.onFlushed(event);
    }

    fn onLinesChanged(context: *anyopaque, event: *const view_events.ViewLinesChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visible_lines.onLinesChanged(event);
    }

    fn onLinesDeleted(context: *anyopaque, event: *const view_events.ViewLinesDeletedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visible_lines.onLinesDeleted(event) catch false;
    }

    fn onLinesInserted(context: *anyopaque, event: *const view_events.ViewLinesInsertedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visible_lines.onLinesInserted(event) catch false;
    }

    fn onScrollChanged(context: *anyopaque, event: *const view_events.ViewScrollChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visible_lines.onScrollChanged(event) or event.scrollLeftChanged;
    }

    fn onTokensChanged(context: *anyopaque, event: *const view_events.ViewTokensChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visible_lines.onTokensChanged(event);
    }

    fn onZonesChanged(context: *anyopaque, event: *const view_events.ViewZonesChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visible_lines.onZonesChanged(event);
    }

    fn onThemeChanged(context: *anyopaque, _: *const view_events.ViewThemeChangedEvent) bool {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.updateOptions();
    }

    fn callbacks() EventHandlerCallbacks {
        return .{
            .onConfigurationChanged = onConfigurationChanged,
            .onCursorStateChanged = onCursorStateChanged,
            .onDecorationsChanged = onDecorationsChanged,
            .onFlushed = onFlushed,
            .onLinesChanged = onLinesChanged,
            .onLinesDeleted = onLinesDeleted,
            .onLinesInserted = onLinesInserted,
            .onScrollChanged = onScrollChanged,
            .onTokensChanged = onTokensChanged,
            .onZonesChanged = onZonesChanged,
            .onThemeChanged = onThemeChanged,
        };
    }

    /// Points the window renderer at its retained line root. The host owns the
    /// root and the line disposal (DOM node destruction + box removal).
    pub fn setDomHost(
        self: *ViewLines,
        doc: *ui.Document,
        root: *ui.Node,
        context: ?*anyopaque,
        dispose: ?*const fn (context: *anyopaque, line: *ViewLine) void,
    ) void {
        self.dom_doc = doc;
        self.dom_root = root;
        self.dispose_context = context;
        self.dispose_fn = dispose;
        self.visible_lines.setDisposeHandler(context, dispose);
    }

    /// Drops the rendered window without running the DOM disposal hook. Used
    /// before a document/surface reset where the whole DOM tree goes away.
    pub fn flushWindow(self: *ViewLines) void {
        self.visible_lines.setDisposeHandler(null, null);
        _ = self.visible_lines.onFlushed(&.{});
        self.dom_doc = null;
        self.dom_root = null;
        self.dispose_context = null;
        self.dispose_fn = null;
    }

    /// Drops the rendered window through the normal disposal path. Used when
    /// the document and its retained roots survive but the viewport changed,
    /// so line nodes and their boxes must be removed before re-rendering.
    pub fn clearWindow(self: *ViewLines) void {
        _ = self.visible_lines.onFlushed(&.{});
        self.dom_doc = null;
        self.dom_root = null;
        self.dispose_context = null;
        self.dispose_fn = null;
    }

    pub fn windowStart(self: *const ViewLines) usize {
        return self.visible_lines.getStartLineNumber();
    }

    pub fn windowEnd(self: *const ViewLines) usize {
        return self.visible_lines.getEndLineNumber();
    }

    pub fn lineAt(self: *const ViewLines, line_number: usize) *ViewLine {
        return self.visible_lines.getVisibleLine(line_number);
    }

    // --- end view event handlers

    fn updateOptions(self: *ViewLines) bool {
        const new_options = ViewLineOptions.init(self.context.configuration, self.context.theme.getType());
        if (self.view_line_options.equals(new_options)) return false;
        self.view_line_options = new_options;
        self.line_factory.options = new_options;
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (end >= start) {
            var line_number = start;
            while (line_number <= end) : (line_number += 1) {
                self.visible_lines.getVisibleLine(line_number).onOptionsChanged(new_options);
            }
        }
        return true;
    }

    fn prepareRenderCallback(part: *ViewPart, _: *RenderingContext) void {
        _ = part;
    }

    fn renderCallback(part: *ViewPart, _: *RestrictedRenderingContext) void {
        _ = part;
    }

    /// Port of upstream `ViewLines.renderText`/`renderLines`: rebuild the
    /// visible window, render each line that changed, and propagate the
    /// maximum line width to the view layout. The terminal view paints the
    /// rendered runs; no DOM is built here.
    /// Records the render pass inputs that stay valid between frames.
    pub fn setViewportData(self: *ViewLines, viewport: *const ViewportData) void {
        self.last_view_model = viewport._model;
        self.last_visible_range = viewport.visibleRange;
    }

    pub fn renderLines(self: *ViewLines, viewport: *const ViewportData) !void {
        self.setViewportData(viewport);
        self.max_line_width = 0;

        try self.visible_lines.syncWindow(viewport);
        const start = viewport.startLineNumber;
        const end = viewport.endLineNumber;
        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            const line = self.visible_lines.getVisibleLine(line_number);
            const delta_top = viewport.relativeVerticalOffset[line_number - start];
            const line_height = self.context.view_layout.getLineHeightForLineNumber(line_number);
            line.layoutLine(line_number, delta_top, line_height);
            if (line.shouldRender()) {
                if (line.renderLine(line_number, delta_top, line_height, viewport, null)) {
                    line.dom_dirty = true;
                }
                line.onDidRender();
            }
            self.max_line_width = @max(self.max_line_width, @as(f64, @floatFromInt(line.getWidth())));
        }
        self.context.view_layout.setMaxLineWidth(self.max_line_width);
    }

    /// Per-line terminal paint data supplied by the host.
    pub const LinePaintData = struct {
        flags: []u32,
        background: ?ui.Color = null,
        base_background: ui.Color = .{ .r = 30, .g = 30, .b = 30 },
        decorations: []const @import("../decorations/decorations.zig").LineDecoration = &.{},
        folded_ellipsis: bool = false,
        folded_ellipsis_style: ui.Style = .{},
        guides: []view_line.ViewLine.Guide = &.{},

        pub fn deinit(self: *LinePaintData, allocator: Allocator) void {
            allocator.free(self.flags);
            if (self.guides.len > 0) allocator.free(self.guides);
        }
    };

    pub const LinePaintProvider = struct {
        context: *anyopaque,
        get: *const fn (context: *anyopaque, view_line: usize) anyerror!LinePaintData,
    };

    /// Terminal `ViewLines.renderText` assembly: paints each visible line into
    /// the document through its ported `ViewLine`.
    pub const ViewportPaintOptions = struct {
        allocator: Allocator,
        doc: *ui.Document,
        root: *ui.Node,
        left_cells: usize,
        width_cells: usize,
        top_row: usize,
        provider: LinePaintProvider,
        style_fn: view_line.ViewLine.PartStyleFn,
        decoration_bits_fn: ?*const fn (classes: []const u8) u32 = null,
    };

    pub fn paintViewport(self: *ViewLines, options: ViewportPaintOptions) !void {
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (start == 0 or end < start) return;

        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            const line = self.visible_lines.getVisibleLine(line_number);
            var data = try options.provider.get(options.provider.context, line_number);
            defer data.deinit(options.allocator);

            const existed = line.dom_node != null;
            const node = try line.paint(options.doc, .{
                .left_cells = options.left_cells,
                .top_cells = @as(isize, @intCast(options.top_row)) + @as(isize, @intFromFloat(self.context.view_layout.getVerticalOffsetForLineNumber(line_number, false))) - @as(isize, self.context.view_layout.getCurrentViewport().top),
                .width_cells = options.width_cells,
                .background = data.background,
                .base_background = data.base_background,
                .decorations = data.decorations,
                .flags = data.flags,
                .decoration_bits_fn = options.decoration_bits_fn,
                .folded_ellipsis = data.folded_ellipsis,
                .folded_ellipsis_style = data.folded_ellipsis_style,
                .guides = data.guides,
            }, options.style_fn);
            if (!existed) _ = try options.root.appendChild(node);
        }
    }

    /// Compatibility wrapper used by the terminal `View`: renders the window
    /// and appends each line's text to `sb`.
    pub fn renderText(self: *ViewLines, viewport: *const ViewportData, sb: *StringBuilder) !void {
        try self.renderLines(viewport);
        const start = viewport.startLineNumber;
        const end = viewport.endLineNumber;
        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            const rendered = self.visible_lines.getVisibleLine(line_number).getRenderedViewLine() orelse continue;
            try sb.appendString(rendered.rendered.bytes);
        }
    }

    /// Upstream `ViewLines._maxLineWidth`, exposed for tests and the View.
    pub fn getMaxLineWidth(self: *const ViewLines) f64 {
        return self.max_line_width;
    }

    /// Port of upstream `ViewLines.getCurrentVisibleRange`.
    pub fn getCurrentVisibleRange(self: *const ViewLines) Range {
        return self.last_visible_range;
    }

    /// Clears retained inputs on every rendered line. Used by the terminal
    /// host because its view-model line buffers are reused between calls.
    /// Invalidates decoration-dependent line caches. The terminal host does
    /// not route `ViewDecorationsChanged` through the ported part list, so it
    /// calls this directly when the model decoration generation changes.
    pub fn invalidateDecorations(self: *ViewLines) void {
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (start == 0 or end < start) return;
        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            self.visible_lines.getVisibleLine(line_number).onDecorationsChanged();
        }
    }

    pub fn invalidateRenderedInputs(self: *ViewLines) void {
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (start == 0 or end < start) return;
        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            self.visible_lines.getVisibleLine(line_number).clearRenderedInput();
        }
    }

    /// Port of upstream `ViewLines.resetLineWidthCaches`: clear the measured
    /// width of every rendered line so the next frame recomputes it.
    pub fn resetLineWidthCaches(self: *ViewLines) void {
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (start == 0 or end < start) return;
        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            self.visible_lines.getVisibleLine(line_number).resetCachedWidth();
        }
    }

    /// The view-line object, used by the terminal host to paint its DOM.
    pub fn getViewLine(self: *const ViewLines, line_number: usize) ?*ViewLine {
        if (self.visible_lines.getStartLineNumber() == 0 or
            line_number < self.visible_lines.getStartLineNumber() or
            line_number > self.visible_lines.getEndLineNumber())
        {
            return null;
        }
        return self.visible_lines.getVisibleLine(line_number);
    }

    /// Maps a terminal line element back to its view line.
    pub fn viewLineNumberForNode(self: *const ViewLines, node: *const ui.Node) ?usize {
        const start = self.visible_lines.getStartLineNumber();
        const end = self.visible_lines.getEndLineNumber();
        if (start == 0 or end < start) return null;
        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            const line = self.visible_lines.getVisibleLine(line_number);
            if (line.dom_node) |dom| {
                if (@intFromPtr(dom) == @intFromPtr(node)) return line_number;
            }
        }
        return null;
    }

    /// The rendered line record, used by the terminal host to paint the runs.
    pub fn getRenderedViewLine(self: *const ViewLines, line_number: usize) ?*const view_line.ViewLine.RenderedViewLine {
        if (self.visible_lines.getStartLineNumber() == 0 or
            line_number < self.visible_lines.getStartLineNumber() or
            line_number > self.visible_lines.getEndLineNumber())
        {
            return null;
        }
        return self.visible_lines.getVisibleLine(line_number).getRenderedViewLine();
    }

    /// Port of upstream `ViewLines.getLineWidth`, in terminal cells.
    pub fn getLineWidth(self: *const ViewLines, line_number: usize) usize {
        if (self.visible_lines.getStartLineNumber() == 0 or
            line_number < self.visible_lines.getStartLineNumber() or
            line_number > self.visible_lines.getEndLineNumber())
        {
            return 0;
        }
        return self.visible_lines.getVisibleLine(line_number).getWidth();
    }

    // --- begin IViewLines

    pub fn interface(self: *ViewLines) IViewLines {
        return .{
            .context = self,
            .lines_visible_ranges_for_range = linesVisibleRangesForRangeThunk,
            .visible_range_for_position = visibleRangeForPositionThunk,
        };
    }

    fn linesVisibleRangesForRangeThunk(context: *anyopaque, range: Range, include_new_lines: bool) ?[]const LineVisibleRanges {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.linesVisibleRangesForRange(range, include_new_lines);
    }

    /// The cell-column ranges covered by `range` on the rendered lines.
    ///
    /// Port of upstream `ViewLines.linesVisibleRangesForRange`. The range is
    /// expressed in view coordinates and is clamped to the current viewport.
    /// Columns are mapped per view line: continuation lines start at column 1
    /// (which is the first cell of their synthetic wrapped indentation), not at
    /// the model line's `minColumn`. When the range crosses a model line break,
    /// upstream widens the last range by one character so the newline itself is
    /// part of the selection; terminal cells use one cell for that character.
    pub fn linesVisibleRangesForRange(self: *ViewLines, range: Range, include_new_lines: bool) ?[]const LineVisibleRanges {
        const original_end_line_number = range.endLineNumber;
        const intersection = Range.intersectRanges(&range, &self.last_visible_range) orelse return null;
        const model = self.last_view_model orelse return null;
        const converter = model.coordinates_converter;

        _ = self.scratch.reset(.retain_capacity);
        const allocator = self.scratch.allocator();
        var result = std.array_list.Managed(LineVisibleRanges).init(allocator);

        var next_line_model_line_number: usize = 0;
        if (include_new_lines) {
            next_line_model_line_number = converter.convertViewPositionToModelPosition(
                converter.context,
                Position.init(intersection.startLineNumber, 1),
            ).lineNumber;
        }

        const rendered_start_line_number = self.visible_lines.getStartLineNumber();
        const rendered_end_line_number = self.visible_lines.getEndLineNumber();

        var line_number = intersection.startLineNumber;
        while (line_number <= intersection.endLineNumber) : (line_number += 1) {
            if (line_number < rendered_start_line_number or line_number > rendered_end_line_number) continue;

            const start_column = if (line_number == intersection.startLineNumber)
                intersection.startColumn
            else
                1;
            const continues_in_next_line = line_number != original_end_line_number;
            const end_column = if (continues_in_next_line)
                model.lineMaxColumn(line_number)
            else
                intersection.endColumn;
            const visible = self.visibleRangesForLineRange(line_number, start_column, end_column) orelse continue;

            var width = visible.width;
            if (include_new_lines and line_number < original_end_line_number) {
                const current_line_model_line_number = next_line_model_line_number;
                next_line_model_line_number = converter.convertViewPositionToModelPosition(
                    converter.context,
                    Position.init(line_number + 1, 1),
                ).lineNumber;
                if (current_line_model_line_number != next_line_model_line_number) {
                    width += 1;
                }
            }

            const ranges = allocator.alloc(HorizontalRange, 1) catch return null;
            ranges[0] = HorizontalRange.init(visible.left, width);
            result.append(.{
                .outsideRenderedLine = visible.outside_rendered_line,
                .lineNumber = line_number,
                .ranges = ranges,
                .continuesOnNextLine = continues_in_next_line,
            }) catch return null;
        }

        if (result.items.len == 0) return null;
        return result.toOwnedSlice() catch null;
    }

    fn visibleRangesForLineRange(
        self: *ViewLines,
        line_number: usize,
        start_column: usize,
        end_column: usize,
    ) ?ViewLine.VisibleRanges {
        const line = self.getViewLine(line_number) orelse return null;
        return line.getVisibleRangesForRange(start_column, end_column);
    }

    fn visibleRangeForPositionThunk(context: *anyopaque, position: Position) ?HorizontalPosition {
        const self: *ViewLines = @ptrCast(@alignCast(context));
        return self.visibleRangeForPosition(position);
    }

    /// The cell-column range of `position`, or null when the line is not
    /// rendered in the current viewport. Port of upstream
    /// `ViewLines.visibleRangeForPosition`.
    pub fn visibleRangeForPosition(self: *ViewLines, position: Position) ?HorizontalPosition {
        const visible = self.visibleRangesForLineRange(position.lineNumber, position.column, position.column) orelse return null;
        return HorizontalPosition.init(visible.outside_rendered_line, visible.left);
    }

    // --- end IViewLines
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const view_model = @import("../../../common/viewModel.zig");
const editor_configuration = @import("../../../common/config/editorConfiguration.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const test_stubs = @import("../../../test/common/viewModelTestStubs.zig");
const languages = @import("../../../common/languages.zig");
const line_tokens = @import("../../../common/tokens/lineTokens.zig");
const TextDirection = @import("../../../common/standalone/standaloneEnums.zig").TextDirection;
const LanguageIdCodec = languages.LanguageIdCodec;
const ViewLineRenderingData = view_model.ViewLineRenderingData;
const IViewLineTokens = line_tokens.IViewLineTokens;

const Fixture = struct {
    allocator: Allocator,
    codec: LanguageIdCodec,
    tokens: line_tokens.LineTokens,
    options: @import("../../config/editorConfiguration.zig").ComputedEditorOptions,
    configuration: editor_configuration.IEditorConfiguration,
    layout: test_stubs.TestViewLayout,
    view_model: test_stubs.TestViewModel,
    context: ViewContext,
    offsets: [1]f64 = .{0},
    viewport: ViewportData,

    fn init(self: *Fixture, allocator: Allocator, content: []const u8) !void {
        self.allocator = allocator;
        self.codec = try LanguageIdCodec.init(allocator);
        errdefer self.codec.deinit();
        var owned_content = std.array_list.Managed(u8).init(allocator);
        errdefer owned_content.deinit();
        try owned_content.appendSlice(content);
        self.tokens = try line_tokens.LineTokens.createEmpty(allocator, owned_content, &self.codec);
        errdefer self.tokens.deinit();

        self.options = @import("../../config/editorConfiguration.zig").ComputedEditorOptions.init();
        self.layout = .{};
        self.view_model = test_stubs.TestViewModel.init(self.layout.interface());
        self.view_model.view_line_data = ViewLineRenderingData.init(
            1,
            content.len + 1,
            content,
            false,
            false,
            false,
            IViewLineTokens.init(&self.tokens),
            &.{},
            4,
            0,
            TextDirection.LTR,
            false,
        );
        self.configuration = .{
            .is_simple_widget = false,
            .context_menu_id = actions.menu_ids.EditorContext,
            .options = self.options.interface(),
        };
        self.context = ViewContext.init(&self.configuration, test_stubs.TestColorTheme.dark(), self.view_model.interface());
        self.viewport = .{
            .selections = &.{},
            .startLineNumber = 1,
            .endLineNumber = 1,
            .relativeVerticalOffset = &self.offsets,
            .visibleRange = Range.init(1, 1, 1, content.len + 1),
            .bigNumbersDelta = 0,
            .whitespaceViewportData = &.{},
            .lineHeight = 19,
            ._model = self.view_model.interface(),
        };
    }

    fn deinit(self: *Fixture) void {
        self.tokens.deinit();
        self.codec.deinit();
    }
};

test "view lines renders the viewport and maps cell ranges" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "a\tb");
    defer fixture.deinit();

    var lines: ViewLines = undefined;
    lines.init(allocator, &fixture.context);
    defer lines.deinit();

    var sb = try StringBuilder.init(allocator, 16);
    defer sb.deinit();
    try lines.renderText(&fixture.viewport, &sb);
    try testing.expectEqualStrings("a   b", sb.build());
    try testing.expectEqual(@as(usize, 5), lines.getLineWidth(1));
    try testing.expectEqual(@as(usize, 0), lines.getLineWidth(2));
    try testing.expectEqual(@as(usize, 1), lines.getCurrentVisibleRange().startLineNumber);
    try testing.expectEqual(@as(f64, 5), lines.getMaxLineWidth());
    try testing.expectEqual(@as(f64, 5), fixture.layout.max_line_width);

    const ranges = lines.linesVisibleRangesForRange(Range.init(1, 2, 1, 4), false).?;
    try testing.expectEqual(@as(usize, 1), ranges.len);
    try testing.expectEqual(@as(i32, 1), ranges[0].ranges[0].left);
    try testing.expectEqual(@as(i32, 4), ranges[0].ranges[0].width);

    const position = lines.visibleRangeForPosition(Position.init(1, 3)).?;
    try testing.expectEqual(@as(i32, 4), position.left);
    try testing.expect(!position.outsideRenderedLine);
}

test "view lines clips ranges to the rendered viewport" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "hello");
    defer fixture.deinit();

    var lines: ViewLines = undefined;
    lines.init(allocator, &fixture.context);
    defer lines.deinit();

    // Before rendering, there is no viewport data.
    try testing.expect(lines.linesVisibleRangesForRange(Range.init(1, 1, 1, 2), false) == null);

    var sb = try StringBuilder.init(allocator, 16);
    defer sb.deinit();
    try lines.renderText(&fixture.viewport, &sb);

    try testing.expect(lines.linesVisibleRangesForRange(Range.init(2, 1, 2, 2), false) == null);
    try testing.expect(lines.visibleRangeForPosition(Position.init(2, 1)) == null);
}
