// Port of the orchestration subset of `src/vs/editor/browser/view.ts`.
//
// The terminal delivers a scheduled render when the window prepares the
// mounted editor. A single pending request stands in for the browser's
// animation-frame handle. View events coalesce through prepareRenderText.
// Later events schedule the next frame. TerminalViewHost supplies viewport
// data and the standalone editor paints the resulting parts into the UI DOM.
const std = @import("std");
const Allocator = std.mem.Allocator;

const render_ctx = @import("./view/renderingContext.zig");
const view_part_mod = @import("./view/viewPart.zig");
const dynamic_overlay_mod = @import("./view/dynamicViewOverlay.zig");
const view_context_mod = @import("../common/viewModel/viewContext.zig");
const view_events = @import("../common/viewEvents.zig");
const viewport_data = @import("../common/viewLayout/viewLinesViewportData.zig");
const StringBuilder = @import("../common/core/stringBuilder.zig").StringBuilder;
const view_lines_mod = @import("./viewParts/viewLines/viewLines.zig");
const content_widgets_mod = @import("./viewParts/contentWidgets/contentWidgets.zig");
const overlay_widgets_mod = @import("./viewParts/overlayWidgets/overlayWidgets.zig");
const margin_mod = @import("./viewParts/margin/margin.zig");
const glyph_margin_mod = @import("./viewParts/glyphMargin/glyphMargin.zig");
const current_line_mod = @import("./viewParts/currentLineHighlight/currentLineHighlight.zig");
const margin_decorations_mod = @import("./viewParts/marginDecorations/marginDecorations.zig");
const editor_scrollbar_mod = @import("./viewParts/editorScrollbar/editorScrollbar.zig");
const view_zones_mod = @import("./viewParts/viewZones/viewZones.zig");
const view_event_handler = @import("../common/viewEventHandler.zig");
const ViewEventHandler = view_event_handler.ViewEventHandler;
const ViewEvent = view_events.ViewEvent;
const Position = @import("../common/core/position.zig").Position;
const ui = @import("ui");

const LineNumbersOverlay = @import("./viewParts/lineNumbers/lineNumbers.zig").LineNumbersOverlay;
const LinesDecorationsOverlay = @import("./viewParts/linesDecorations/linesDecorations.zig").LinesDecorationsOverlay;
const FoldingDecorationProvider = @import("./viewParts/margin/foldingDecorations.zig").FoldingDecorationProvider;
const PositionAffinity = @import("../common/model.zig").PositionAffinity;

const RenderingContext = render_ctx.RenderingContext;
const RestrictedRenderingContext = render_ctx.RestrictedRenderingContext;
const ViewPart = view_part_mod.ViewPart;
const DynamicViewOverlay = dynamic_overlay_mod.DynamicViewOverlay;
const ViewContext = view_context_mod.ViewContext;
const ViewportData = viewport_data.ViewportData;
const ViewLines = view_lines_mod.ViewLines;
const ViewContentWidgets = content_widgets_mod.ViewContentWidgets;
const ViewOverlayWidgets = overlay_widgets_mod.ViewOverlayWidgets;
const TerminalMargin = margin_mod.TerminalMargin;
const TerminalScrollbar = editor_scrollbar_mod.TerminalScrollbar;
const IContentWidget = @import("./editorBrowser.zig").IContentWidget;
const IOverlayWidget = @import("./editorBrowser.zig").IOverlayWidget;
const RetainedViewPartHost = @import("./editorBrowser.zig").RetainedViewPartHost;

/// Terminal `View`: owns the view lines, view parts and dynamic overlays, and
/// fans view events out to them.
pub const View = struct {
    allocator: Allocator,
    context: *ViewContext,
    view_lines: ViewLines,
    content_widgets: ViewContentWidgets,
    overlay_widgets: ViewOverlayWidgets,
    margin: TerminalMargin,
    scrollbar: TerminalScrollbar,
    view_zones: view_zones_mod.ViewZones,
    view_parts: std.array_list.Managed(*ViewPart),
    /// Parts collected after the text pass and prepared/rendered by the host
    /// in the upstream coordinated-rendering stages.
    pending_parts: std.array_list.Managed(*ViewPart),
    content_overlays: std.array_list.Managed(*DynamicViewOverlay),
    is_focused: bool = false,
    handler: ViewEventHandler = .{},
    render_scheduled: bool = true,

    pub fn init(self: *View, allocator: Allocator, context: *ViewContext) void {
        self.* = .{
            .allocator = allocator,
            .context = context,
            .view_lines = undefined,
            .content_widgets = ViewContentWidgets.init(allocator),
            .overlay_widgets = ViewOverlayWidgets.init(allocator),
            .margin = TerminalMargin.init(allocator),
            .scrollbar = TerminalScrollbar.init(allocator),
            .view_zones = view_zones_mod.ViewZones.init(allocator),
            .view_parts = std.array_list.Managed(*ViewPart).init(allocator),
            .pending_parts = std.array_list.Managed(*ViewPart).init(allocator),
            .content_overlays = std.array_list.Managed(*DynamicViewOverlay).init(allocator),
        };
        // Upstream registers the `View` handler first so it can update the
        // shared view context (theme, layout) before the other parts read it.
        self.handler = ViewEventHandler.init(self, handlerCallbacks());
        context.addEventHandler(&self.handler);
        self.view_lines.init(allocator, context);
    }

    pub fn deinit(self: *View) void {
        self.context.removeEventHandler(&self.handler);
        self.view_zones.deinit();
        self.view_lines.deinit();
        self.content_widgets.deinit();
        self.overlay_widgets.deinit();
        self.margin.deinit();
        self.scrollbar.deinit();
        self.view_parts.deinit();
        self.pending_parts.deinit();
        self.content_overlays.deinit();
    }

    pub fn addViewPart(self: *View, part: *ViewPart) !void {
        try self.view_parts.append(part);
    }

    pub fn addContentOverlay(self: *View, overlay: *DynamicViewOverlay) !void {
        try self.content_overlays.append(overlay);
    }

    pub fn getViewLines(self: *View) *ViewLines {
        return &self.view_lines;
    }

    pub fn viewLinesConst(self: *const View) *const ViewLines {
        return &self.view_lines;
    }
    /// Port of `View.addContentWidget`/`removeContentWidget`.
    pub fn addContentWidget(self: *View, widget: IContentWidget) !void {
        try self.content_widgets.add(widget);
    }

    pub fn removeContentWidget(self: *View, id: []const u8) bool {
        return self.content_widgets.remove(id);
    }

    /// Port of `View.addOverlayWidget`/`removeOverlayWidget`.
    pub fn addOverlayWidget(self: *View, widget: IOverlayWidget) !void {
        try self.overlay_widgets.add(widget);
    }

    pub fn removeOverlayWidget(self: *View, id: []const u8) bool {
        return self.overlay_widgets.remove(id);
    }

    pub fn contentWidgets(self: *View) *ViewContentWidgets {
        return &self.content_widgets;
    }

    pub fn contentWidgetsConst(self: *const View) *const ViewContentWidgets {
        return &self.content_widgets;
    }

    pub fn overlayWidgets(self: *View) *ViewOverlayWidgets {
        return &self.overlay_widgets;
    }

    pub fn overlayWidgetsConst(self: *const View) *const ViewOverlayWidgets {
        return &self.overlay_widgets;
    }
    pub fn marginPart(self: *View) *TerminalMargin {
        return &self.margin;
    }

    pub fn scrollbarPart(self: *View) *TerminalScrollbar {
        return &self.scrollbar;
    }

    pub fn scrollbarPartConst(self: *const View) *const TerminalScrollbar {
        return &self.scrollbar;
    }

    /// Terminal paint-boundary assembly: paints the margin, scrollbar,
    /// overlay widgets and content widgets into the document. The line pass is
    /// driven separately through `ViewLines.paintViewport`.
    ///
    /// Each chrome part owns a stable container, so the parts that retain their
    /// DOM (margin rows, scrollbar cells, widget containers) can update only
    /// their own subtree. Widgets are rebuilt per frame, as upstream does, but
    /// only their containers are replaced and re-added to the box tree.
    pub const DocumentPartsOptions = struct {
        doc: *ui.Document,
        tree: *ui.BoxTree,
        gutter_root: *ui.Node,
        zone_content_root: *ui.Node,
        zone_margin_root: *ui.Node,
        scrollbar_root: *ui.Node,
        overlay_widgets_root: *ui.Node,
        content_widgets_root: *ui.Node,
        /// Upstream overflowing hosts; null keeps overflow widgets in the
        /// ordinary root while they still escape text-area clamping.
        overflowing_content_widgets_root: ?*ui.Node = null,
        overflowing_overlay_widgets_root: ?*ui.Node = null,
        allow_overflow: bool = false,
        /// Explicit box-tree sync for retained parts; null while a full box
        /// rebuild is pending and the boxes are rebuilt from the DOM instead.
        host: ?*RetainedViewPartHost,
        margin_context: margin_mod.MarginContext,
        cols: usize,
        text_height: usize,
        text_right: usize,
        gutter: usize,
        tab_size: usize,
        scroll_left: usize = 0,
        scrollbar_width: usize,
        line_numbers: *const LineNumbersOverlay,
        line_decorations: *const LinesDecorationsOverlay,
        glyph_margin: *const glyph_margin_mod.GlyphMarginWidgets,
        line_highlight: ?*const current_line_mod.AbstractLineHighlightOverlay,
        margin_decorations: *const margin_decorations_mod.MarginViewLineDecorationsOverlay,
        folding: *const FoldingDecorationProvider,
    };

    pub fn renderDocumentParts(self: *View, options: DocumentPartsOptions) !void {
        const host = options.host;
        self.content_widgets.prepareRender(
            self.context.view_model,
            &self.view_lines,
            options.cols,
            options.text_right,
            options.text_height,
            options.gutter,
            options.scroll_left,
            options.allow_overflow,
        );
        try self.view_zones.renderDocument(options.doc, options.zone_content_root, options.zone_margin_root, options.gutter, options.text_right -| options.gutter, options.scroll_left, host);
        try self.margin.render(
            options.doc,
            options.gutter_root,
            options.margin_context,
            options.line_numbers,
            options.line_decorations,
            options.glyph_margin,
            options.line_highlight,
            options.margin_decorations,
            options.folding,
            options.gutter,
            options.text_height,
            host,
        );
        try self.scrollbar.render(
            options.doc,
            options.scrollbar_root,
            options.margin_context.layout,
            options.text_height,
            options.cols,
            options.scrollbar_width,
            host,
        );

        try self.scrollbar.renderHorizontal(options.doc, options.scrollbar_root, options.margin_context.layout, options.gutter, host);

        try self.content_widgets.render(
            options.doc,
            options.tree,
            options.content_widgets_root,
            options.overflowing_content_widgets_root,
            options.allow_overflow,
            options.text_right,
        );
        if (host) |retained| {
            for (self.content_widgets.entries.items) |entry| {
                if (entry.reused) {
                    try retained.rebuildSubtree(entry.container);
                } else {
                    try retained.addSubtree(entry.container);
                }
            }
        }

        // As in View.ts, content widgets establish the anchors for overlays.
        try self.overlay_widgets.renderRetainedWithOverflow(
            options.doc,
            options.overlay_widgets_root,
            options.overflowing_overlay_widgets_root,
            options.allow_overflow,
            options.cols,
            options.text_height,
            host,
        );
        self.context.view_layout.setOverlayMinWidth(self.overlay_widgets.maxMinContentWidth());
    }

    /// Port of upstream `View._getViewPartsToRender`. The coordinated
    /// render owns this list through both remaining stages.
    fn getViewPartsToRender(self: *View) !void {
        self.pending_parts.clearRetainingCapacity();
        for (self.view_parts.items) |part| {
            if (part.handler.shouldRender()) try self.pending_parts.append(part);
        }
    }

    /// Port of upstream `View.getLineWidth`, in terminal cells. Model line
    /// numbers are converted to view lines exactly like upstream; -1 means the
    /// line is outside the rendered window.
    pub fn getLineWidth(self: *View, model_line_number: usize) i32 {
        const converter = self.context.view_model.coordinates_converter;
        const model_position = Position.init(model_line_number, self.context.view_model.lineMaxColumn(model_line_number));
        const view_position = converter.convertModelPositionToViewPosition(
            converter.context,
            model_position,
            .None,
            false,
            false,
        );
        return self.view_lines.getLineWidth(view_position.lineNumber);
    }

    /// Port of upstream `View.resetLineWidthCaches`.
    pub fn resetLineWidthCaches(self: *View) void {
        self.view_lines.resetLineWidthCaches();
    }

    /// Port of upstream `View.getOffsetForColumn`, in terminal cells. Returns
    /// null when the position is outside the rendered lines.
    pub fn getOffsetForColumn(self: *View, model_line_number: usize, model_column: usize) ?f64 {
        const converter = self.context.view_model.coordinates_converter;
        // Upstream validates the position against the model before converting.
        // The view model contract exposes line counts/columns but not the model
        // itself; clamp the line and let the converter clamp the column, which
        // is the same ordering the browser uses (`validatePosition` first).
        const line_number = @min(@max(model_line_number, 1), self.context.view_model.lineCount());
        const column = @max(model_column, 1);
        const model_position = Position.init(line_number, column);
        const view_position = converter.convertModelPositionToViewPosition(
            converter.context,
            model_position,
            .None,
            false,
            false,
        );
        const range = self.view_lines.visibleRangeForPosition(view_position) orelse return null;
        return @floatFromInt(range.left);
    }

    /// Port of upstream `View.focus`.
    pub fn focus(self: *View) void {
        _ = self.setFocused(true);
    }

    /// Port of upstream `View.isFocused`.
    pub fn isFocused(self: *const View) bool {
        return self.is_focused;
    }

    pub fn hasFocus(self: *const View) bool {
        return self.is_focused;
    }

    /// Broadcasts a focus change to the parts and overlays.
    pub fn setFocused(self: *View, focused: bool) bool {
        const changed = self.is_focused != focused;
        self.is_focused = focused;
        // Upstream `View` forwards focus to the view model, which owns the
        // focus event state; the terminal host projection may be a no-op.
        self.context.view_model.setFocus(focused);
        // Part/overlay handlers are registered with the view event dispatcher;
        // the focus event reaches them there, not through a manual fan-out.
        return changed;
    }

    /// Port of upstream `View.handleEvents`: dispatch the events to the view
    /// handler and mark the view dirty so the host schedules a render.
    pub fn handleEvents(self: *View, events: []const ViewEvent) void {
        // Every upstream `View` handler schedules a render in `handleEvents`;
        // the callback table below mirrors that for every event type.
        self.handler.handleEvents(events);
    }

    pub fn shouldRender(self: *const View) bool {
        return self.render_scheduled;
    }

    /// View.render(now, everything) forces every part for a full redraw.
    /// Dynamic overlays are separate from ViewPart in the cell renderer.
    pub fn forceShouldRender(self: *View) void {
        self.view_lines.forceShouldRender();
        for (self.view_parts.items) |part| part.handler.forceShouldRender();
        for (self.content_overlays.items) |overlay| overlay.handler.forceShouldRender();
        self.scheduleRender();
    }

    pub fn scheduleRender(self: *View) void {
        self.render_scheduled = true;
    }

    pub fn finishPreparingText(self: *View) void {
        self.render_scheduled = false;
    }

    /// Upstream coordinated-rendering stage 1: notify every dirty part before
    /// the text pass and reset the pending-part collection.
    pub fn prepareRenderText(self: *View, viewport: *const ViewportData) bool {
        // Release the scheduled request even when no part needs rendering.
        // Events during the following stages must request another frame.
        defer self.finishPreparingText();
        self.pending_parts.clearRetainingCapacity();
        if (!self.hasDirtyParts()) return false;
        self.context.view_model.setViewport(viewport.startLineNumber, viewport.endLineNumber, viewport.centeredLineNumber);
        for (self.view_parts.items) |part| {
            if (part.handler.shouldRender()) part.onBeforeRender(viewport);
        }
        return true;
    }

    fn hasDirtyParts(self: *const View) bool {
        if (self.view_lines.shouldRender()) return true;
        for (self.view_parts.items) |part| if (part.handler.shouldRender()) return true;
        // Dynamic overlays are registered separately in the terminal view.
        for (self.content_overlays.items) |overlay| if (overlay.handler.shouldRender()) return true;
        return false;
    }

    /// Upstream coordinated-rendering stage 2: render the text lines and
    /// collect the parts that need a paint pass afterwards.
    pub fn renderTextLines(self: *View, viewport: *const ViewportData, sb: ?*StringBuilder) !void {
        errdefer self.scheduleRender();
        if (self.view_lines.shouldRender()) {
            try self.view_lines.renderText(viewport, sb);
            self.view_lines.onDidRender();
        }
        // Rendering lines may itself dispatch a scroll event.
        try self.getViewPartsToRender();
    }

    /// Upstream coordinated-rendering stage 3: prepare the content overlays
    /// and collected view parts.
    pub fn prepareRender(self: *View, viewport: *const ViewportData) void {
        var rendering = RenderingContext.init(self.context.view_layout, viewport, self.view_lines.interface());
        for (self.content_overlays.items) |overlay| {
            if (!overlay.handler.shouldRender()) continue;
            overlay.prepareRender(&rendering);
            overlay.handler.onDidRender();
        }
        for (self.pending_parts.items) |part| part.prepareRender(&rendering);
    }

    /// Upstream coordinated-rendering stage 4: paint the collected parts and
    /// clear their dirty bits.
    pub fn renderParts(self: *View, viewport: *const ViewportData) void {
        var restricted = RestrictedRenderingContext.init(self.context.view_layout, viewport);
        for (self.pending_parts.items) |part| {
            part.render(&restricted);
            part.handler.onDidRender();
        }
        self.pending_parts.clearRetainingCapacity();
    }

    /// Port of upstream `View._flushAccumulatedAndRenderNow`.
    pub fn flushAccumulatedAndRenderNow(self: *View, viewport: *const ViewportData, sb: ?*StringBuilder) !void {
        if (!self.prepareRenderText(viewport)) return;
        try self.renderTextLines(viewport, sb);
        self.prepareRender(viewport);
        self.renderParts(viewport);
    }

    /// View event callbacks. Upstream `View` extends `ViewEventHandler`; the Zig
    /// port uses the callback table and marks the view dirty on every event.
    fn handlerCallbacks() view_event_handler.EventHandlerCallbacks {
        return .{
            .onCompositionStart = markDirtyCompositionStart,
            .onCompositionEnd = markDirtyCompositionEnd,
            .onConfigurationChanged = markDirtyConfiguration,
            .onCursorStateChanged = markDirtyCursor,
            .onDecorationsChanged = markDirtyDecorations,
            .onFlushed = markDirtyFlushed,
            .onFocusChanged = markDirtyFocus,
            .onLanguageConfigurationChanged = markDirtyLanguageConfiguration,
            .onLineMappingChanged = markDirtyLineMapping,
            .onLinesChanged = markDirtyLines,
            .onLinesDeleted = markDirtyLinesDeleted,
            .onLinesInserted = markDirtyLinesInserted,
            .onRevealRangeRequest = markDirtyRevealRange,
            .onScrollChanged = markDirtyScroll,
            .onThemeChanged = markDirtyTheme,
            .onTokensChanged = markDirtyTokens,
            .onTokensColorsChanged = markDirtyTokensColors,
            .onZonesChanged = markDirtyZones,
        };
    }

    fn markDirty(context: *anyopaque) *View {
        const view: *View = @ptrCast(@alignCast(context));
        view.scheduleRender();
        return view;
    }

    fn markDirtyCompositionStart(context: *anyopaque, _: *const view_events.ViewCompositionStartEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyCompositionEnd(context: *anyopaque, _: *const view_events.ViewCompositionEndEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyConfiguration(context: *anyopaque, _: *const view_events.ViewConfigurationChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyCursor(context: *anyopaque, _: *const view_events.ViewCursorStateChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyDecorations(context: *anyopaque, _: *const view_events.ViewDecorationsChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyFlushed(context: *anyopaque, _: *const view_events.ViewFlushedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyFocus(context: *anyopaque, event: *const view_events.ViewFocusChangedEvent) bool {
        const view = markDirty(context);
        view.is_focused = event.isFocused;
        return false;
    }
    fn markDirtyLanguageConfiguration(context: *anyopaque, _: *const view_events.ViewLanguageConfigurationEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyLineMapping(context: *anyopaque, _: *const view_events.ViewLineMappingChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyLines(context: *anyopaque, _: *const view_events.ViewLinesChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyLinesDeleted(context: *anyopaque, _: *const view_events.ViewLinesDeletedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyLinesInserted(context: *anyopaque, _: *const view_events.ViewLinesInsertedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyRevealRange(context: *anyopaque, _: *const view_events.ViewRevealRangeRequestEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyScroll(context: *anyopaque, _: *const view_events.ViewScrollChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyTheme(context: *anyopaque, event: *const view_events.ViewThemeChangedEvent) bool {
        const view = markDirty(context);
        view.context.theme.update(event.theme.*);
        return false;
    }
    fn markDirtyTokens(context: *anyopaque, _: *const view_events.ViewTokensChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyTokensColors(context: *anyopaque, _: *const view_events.ViewTokensColorsChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
    fn markDirtyZones(context: *anyopaque, _: *const view_events.ViewZonesChangedEvent) bool {
        _ = markDirty(context);
        return false;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const editor_configuration = @import("../common/config/editorConfiguration.zig");
const browser_config = @import("./config/editorConfiguration.zig");
const actions = @import("../../platform/actions/common/actions.zig");
const test_stubs = @import("../test/common/viewModelTestStubs.zig");
const view_model = @import("../common/viewModel.zig");
const languages = @import("../common/languages.zig");
const line_tokens = @import("../common/tokens/lineTokens.zig");
const Range = @import("../common/core/range.zig").Range;
const TextDirection = @import("../common/standalone/standaloneEnums.zig").TextDirection;
const LanguageIdCodec = languages.LanguageIdCodec;
const ViewLineRenderingData = view_model.ViewLineRenderingData;
const IViewLineTokens = line_tokens.IViewLineTokens;

const Fixture = struct {
    allocator: Allocator,
    codec: LanguageIdCodec,
    tokens: line_tokens.LineTokens,
    options: browser_config.ComputedEditorOptions,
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
        var owned_content: std.ArrayList(u8) = .empty;
        errdefer owned_content.deinit(allocator);
        try owned_content.appendSlice(allocator, content);
        self.tokens = try line_tokens.LineTokens.createEmpty(allocator, owned_content, &self.codec);
        errdefer self.tokens.deinit();

        self.options = browser_config.ComputedEditorOptions.init();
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
            .centeredLineNumber = 1,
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

const FakePart = struct {
    base: ViewPart,
    prepared: usize = 0,
    rendered: usize = 0,
    configurations: usize = 0,
    focus_events: usize = 0,
    render_wanted: bool = true,

    fn prepare(part: *ViewPart, _: *RenderingContext) void {
        const self: *FakePart = @fieldParentPtr("base", part);
        self.prepared += 1;
    }

    fn render(part: *ViewPart, _: *RestrictedRenderingContext) void {
        const self: *FakePart = @fieldParentPtr("base", part);
        self.rendered += 1;
    }

    fn onConfigurationChanged(context: *anyopaque, _: *const view_events.ViewConfigurationChangedEvent) bool {
        const self: *FakePart = @ptrCast(@alignCast(context));
        self.configurations += 1;
        return self.render_wanted;
    }

    fn onFocusChanged(context: *anyopaque, _: *const view_events.ViewFocusChangedEvent) bool {
        const self: *FakePart = @ptrCast(@alignCast(context));
        self.focus_events += 1;
        return true;
    }
};

const FakeOverlay = struct {
    base: DynamicViewOverlay,
    prepared: usize = 0,

    fn prepare(overlay: *DynamicViewOverlay, _: *const RenderingContext) void {
        const self: *FakeOverlay = @fieldParentPtr("base", overlay);
        self.prepared += 1;
    }

    fn render(_: *DynamicViewOverlay, _: usize, _: usize) []const u8 {
        return "";
    }
};

test "view renders lines and drives view parts" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "hello");
    defer fixture.deinit();

    var view: View = undefined;
    view.init(allocator, &fixture.context);
    defer view.deinit();

    var part = FakePart{ .base = undefined };
    part.base.initWithHandlerContext(&fixture.context, &part, .{
        .onConfigurationChanged = FakePart.onConfigurationChanged,
        .onFocusChanged = FakePart.onFocusChanged,
    }, FakePart.prepare, FakePart.render);
    try view.addViewPart(&part.base);

    var sb = try StringBuilder.init(allocator, 16);
    defer sb.deinit();
    try view.flushAccumulatedAndRenderNow(&fixture.viewport, &sb);
    try testing.expectEqualStrings("hello", sb.build());
    try testing.expectEqual(@as(usize, 1), part.prepared);
    try testing.expectEqual(@as(usize, 1), part.rendered);

    // A second render only renders parts that ask for it; the text view lines
    // were marked rendered and do not append their text again.
    sb.reset();
    try view.flushAccumulatedAndRenderNow(&fixture.viewport, &sb);
    try testing.expectEqualStrings("", sb.build());
    try testing.expectEqual(@as(usize, 1), part.prepared);

    try testing.expectEqual(1, fixture.view_model.viewport_hint_calls);
    view.view_lines.forceShouldRender();
    try view.flushAccumulatedAndRenderNow(&fixture.viewport, &sb);
    try testing.expectEqual(2, fixture.view_model.viewport_hint_calls);
    try testing.expectEqualStrings("hello", sb.build());
    try testing.expectEqual(1, part.rendered);

    sb.reset();
    view.forceShouldRender();
    try testing.expect(view.shouldRender());
    try view.flushAccumulatedAndRenderNow(&fixture.viewport, &sb);
    try testing.expectEqualStrings("hello", sb.build());
    try testing.expectEqual(2, part.prepared);
    try testing.expectEqual(2, part.rendered);
    try testing.expect(!view.shouldRender());
}

test "view fans configuration and focus events out to parts and overlays" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "x");
    defer fixture.deinit();

    var view: View = undefined;
    view.init(allocator, &fixture.context);
    defer view.deinit();

    var part = FakePart{ .base = undefined };
    part.base.initWithHandlerContext(&fixture.context, &part, .{
        .onConfigurationChanged = FakePart.onConfigurationChanged,
        .onFocusChanged = FakePart.onFocusChanged,
    }, FakePart.prepare, FakePart.render);
    try view.addViewPart(&part.base);

    var overlay = FakeOverlay{ .base = undefined };
    overlay.base.init(&fixture.context, .{}, FakeOverlay.prepare, FakeOverlay.render);
    try view.addContentOverlay(&overlay.base);

    const editor_options = @import("../common/config/editorOptions.zig");
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var values: [option_count]bool = @splat(false);
    // `ViewLines` is a view part registered on the context; it must receive
    // the same configuration event or its line options stay at their initial
    // values (for example `renderWhitespace` would never turn on).
    values[@backingInt(editor_options.EditorOption.renderWhitespace)] = true;
    fixture.options.set(.renderWhitespace, .all);
    const configuration_event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&values),
    );
    fixture.view_model.dispatchConfiguration(&configuration_event);
    try testing.expectEqual(@as(usize, 1), part.configurations);
    try testing.expectEqual(
        editor_options.RenderWhitespace.all,
        view.view_lines.view_line_options.render_whitespace,
    );

    try testing.expect(view.setFocused(true));
    try testing.expect(view.hasFocus());
    const focus_event = view_events.ViewFocusChangedEvent{ .isFocused = true };
    fixture.view_model.dispatchFocus(&focus_event);
    try testing.expectEqual(@as(usize, 1), part.focus_events);
}

test "view exposes line widths, cell offsets and width cache reset" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "a\tb");
    defer fixture.deinit();

    var view: View = undefined;
    view.init(allocator, &fixture.context);
    defer view.deinit();

    var sb = try StringBuilder.init(allocator, 16);
    defer sb.deinit();

    try testing.expect(view.getOffsetForColumn(1, 3) == null);
    try view.flushAccumulatedAndRenderNow(&fixture.viewport, &sb);
    try testing.expectEqual(@as(i32, 5), view.getLineWidth(1));
    try testing.expectEqual(@as(f64, 4), view.getOffsetForColumn(1, 3).?);
    // Invalid positions are validated before conversion, like upstream.
    try testing.expectEqual(view.getOffsetForColumn(1, 1).?, view.getOffsetForColumn(0, 0).?);
    try testing.expectEqual(view.getOffsetForColumn(1, 4).?, view.getOffsetForColumn(99, 99).?);

    view.resetLineWidthCaches();
    try testing.expectEqual(@as(i32, 5), view.getLineWidth(1));

    try testing.expect(view.isFocused() == false);
    view.focus();
    try testing.expect(view.isFocused());

    try view.getViewPartsToRender();
    try testing.expectEqual(@as(usize, 0), view.pending_parts.items.len);
}

test "view is a view event handler and schedules render on events" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "x");
    defer fixture.deinit();

    var view: View = undefined;
    view.init(allocator, &fixture.context);
    defer view.deinit();

    try testing.expect(fixture.view_model.added_handlers >= 1);
    try testing.expect(view.shouldRender());
    try testing.expect(view.prepareRenderText(&fixture.viewport));
    try testing.expect(!view.shouldRender());

    view.handleEvents(&[_]ViewEvent{
        .{ .ViewFocusChanged = .{ .isFocused = true } },
    });
    try testing.expect(view.shouldRender());
    try testing.expect(view.hasFocus());
}

test "view keeps an event raised during rendering for the next frame" {
    const allocator = testing.allocator;
    var fixture: Fixture = undefined;
    try fixture.init(allocator, "x");
    defer fixture.deinit();

    var view: View = undefined;
    view.init(allocator, &fixture.context);
    defer view.deinit();

    var sb = try StringBuilder.init(allocator, 16);
    defer sb.deinit();
    try testing.expect(view.prepareRenderText(&fixture.viewport));
    try testing.expectEqual(@as(usize, 1), fixture.view_model.viewport_hint_calls);
    try testing.expectEqual(fixture.viewport.startLineNumber, fixture.view_model.viewport_hint_start);
    try testing.expectEqual(fixture.viewport.endLineNumber, fixture.view_model.viewport_hint_end);
    try testing.expectEqual(fixture.viewport.centeredLineNumber, fixture.view_model.viewport_hint_centered);
    try view.renderTextLines(&fixture.viewport, &sb);
    // A render stage may emit a view event after upstream has released the
    // current frame's scheduling token (for example a deferred horizontal
    // reveal changing the scroll position). The remaining render stages
    // must not discard that request.
    // This is the handler the view-model dispatcher calls. Composition events
    // have no View state to update, but upstream `View.handleEvents` still
    // schedules a render for them.
    view.handler.handleEvents(&[_]ViewEvent{
        .{ .ViewCompositionStart = .{} },
    });
    view.prepareRender(&fixture.viewport);
    view.renderParts(&fixture.viewport);
    try testing.expect(view.shouldRender());

    // A composition event schedules a frame without dirtying a part.
    // Consume the request without sending another viewport hint.
    try view.flushAccumulatedAndRenderNow(&fixture.viewport, &sb);
    try testing.expectEqual(@as(usize, 1), fixture.view_model.viewport_hint_calls);
    try testing.expect(!view.shouldRender());
}
