// Terminal subset of `src/vs/editor/common/viewModel/viewModelImpl.ts`.
//
// The terminal view model owns the projected lines, coordinates converter and
// selections, and exposes the `IViewModel` surface the ported view parts read.
// The host supplies selection, focus and viewport geometry. Both the standalone
// view model and the terminal editor project model token changes through the
// coordinates converter and dispatch view events before outgoing model events.
const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;

const view_model = @import("../viewModel.zig");
const editor_configuration = @import("../config/editorConfiguration.zig");
const editor_options = @import("../config/editorOptions.zig");
const text_model = @import("../model/textModel.zig");
const view_model_lines = @import("./viewModelLines.zig");
const glyph_lanes = @import("./glyphLanesModel.zig");
const coordinates_converter = @import("../coordinatesConverter.zig");
const view_model_decorations = @import("./viewModelDecorations.zig");
const CoordinatesConverter = view_model_lines.CoordinatesConverter;
const Selection = @import("../core/selection.zig").Selection;
const Range = @import("../core/range.zig").Range;
const Position = @import("../core/position.zig").Position;
const Viewport = view_model.Viewport;
const TextDirection = @import("../standalone/standaloneEnums.zig").TextDirection;

const IViewModel = view_model.IViewModel;
const IViewLayout = view_model.IViewLayout;
const ICoordinatesConverter = coordinates_converter.ICoordinatesConverter;
const ViewLineData = view_model.ViewLineData;
const ViewLineRenderingData = view_model.ViewLineRenderingData;
const ViewModelDecoration = @import("./viewModelDecoration.zig").ViewModelDecoration;
const IActiveIndentGuideInfo = @import("../textModelGuides.zig").IActiveIndentGuideInfo;
const BracketGuideOptions = @import("../textModelGuides.zig").BracketGuideOptions;
const LineGuides = @import("../textModelGuides.zig").LineGuides;
const ModelDecoration = @import("../model.zig").ModelDecoration;
const TrackedRangeStickiness = @import("../model.zig").TrackedRangeStickiness;
const InternalModelContentChangeEvent = @import("../textModelEvents.zig").InternalModelContentChangeEvent;
const view_events = @import("../viewEvents.zig");
const ViewEventHandler = @import("../viewEventHandler.zig").ViewEventHandler;
const ViewModelEventDispatcher = @import("../viewModelEventDispatcher.zig").ViewModelEventDispatcher;

pub fn getAllOverviewRulerDecorations(model: *text_model.TextModel, converter: ICoordinatesConverter, allocator: Allocator, editor_id: usize) ![]view_model.OverviewDecoration {
    const model_decorations = try model.getOverviewRulerDecorations(0, false);
    defer model.getAllocator().free(model_decorations);

    // Upstream OverviewRulerDecorations.accept. Sort the small set of color
    // groups and preserve the order of the ranges within each group.
    const Group = struct {
        color: [3]u8,
        theme_id: ?[]const u8 = null,
        z_index: i32,
        ranges: std.ArrayList(view_model.OverviewDecoration) = .empty,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            if (a.z_index != b.z_index) return a.z_index < b.z_index;
            return std.mem.order(u8, &a.color, &b.color) == .lt;
        }
    };
    var groups: std.ArrayList(Group) = .empty;
    defer {
        for (groups.items) |*group| group.ranges.deinit(allocator);
        groups.deinit(allocator);
    }
    var indices = std.AutoHashMap([3]u8, usize).init(allocator);
    defer indices.deinit();
    for (model_decorations) |decoration| {
        if (!decoration.visibleTo(editor_id)) continue;
        const ruler = decoration.options.overviewRuler orelse continue;
        const color = ruler.color orelse continue;
        const lane = overviewRulerLaneFromModel(ruler.position);
        const range = decoration.range;
        const start = converter.getViewLineNumberOfModelPosition(converter.context, range.startLineNumber, range.startColumn);
        const end = converter.getViewLineNumberOfModelPosition(converter.context, range.endLineNumber, range.endColumn);
        const entry = try indices.getOrPut(color);
        if (!entry.found_existing) {
            entry.value_ptr.* = groups.items.len;
            try groups.append(allocator, .{ .color = color, .theme_id = ruler.theme_id, .z_index = @intCast(decoration.options.zIndex orelse 0) });
        }
        const group = &groups.items[entry.value_ptr.*];
        if (group.ranges.items.len > 0) {
            const previous = &group.ranges.items[group.ranges.items.len - 1];
            if (previous.lane == lane and previous.end_line_number + 1 >= start) {
                previous.end_line_number = @max(previous.end_line_number, end);
                continue;
            }
        }
        try group.ranges.append(allocator, .{ .start_line_number = start, .end_line_number = @max(start, end), .color = color, .theme_id = ruler.theme_id, .lane = lane, .z_index = group.z_index });
    }
    support_sort.unstable(Group, groups.items, {}, Group.lessThan);
    var result: std.ArrayList(view_model.OverviewDecoration) = .empty;
    defer result.deinit(allocator);
    for (groups.items) |group| try result.appendSlice(allocator, group.ranges.items);
    return result.toOwnedSlice(allocator);
}

fn overviewRulerLaneFromModel(lane: @import("../model.zig").OverviewRulerLane) view_model.OverviewLane {
    return switch (lane) {
        .Left => .left,
        .Center => .center,
        .Right => .right,
        .Full => .full,
    };
}

const IViewState = @import("../editorCommon.zig").IViewState;
const ViewLayout = @import("../viewLayout/viewLayout.zig").ViewLayout;

const ModelTokensChangedEvent = @import("../textModelEvents.zig").ModelTokensChangedEvent;

/// ViewModelImpl's model.onDidChangeTokens listener. Project the entire
/// changed model line, including every continuation row after wrapping.
pub fn onModelTokensChanged(
    model: *text_model.TextModel,
    converter: ICoordinatesConverter,
    dispatcher: *ViewModelEventDispatcher,
    event: ModelTokensChangedEvent,
) !void {
    const allocator = dispatcher.allocator;
    const ranges = try allocator.alloc(view_events.ViewTokensChangedRange, event.ranges.len);
    defer allocator.free(ranges);
    for (event.ranges, ranges) |source, *target| {
        const start = Position.init(source.fromLineNumber, 1);
        const end = Position.init(source.toLineNumber, model.getLineMaxColumn(source.toLineNumber));
        target.* = .{
            .fromLineNumber = converter.convertModelPositionToViewPosition(converter.context, start, .None, false, false).lineNumber,
            .toLineNumber = converter.convertModelPositionToViewPosition(converter.context, end, .None, false, false).lineNumber,
        };
    }
    dispatcher.emitSingleViewEvent(.{ .ViewTokensChanged = .{ .ranges = ranges } });
    dispatcher.emitOutgoingEvent(.{ .ModelTokensChanged = .{ .event = .{
        .semanticTokensApplied = event.semanticTokensApplied,
        .ranges = try allocator.dupe(@import("../textModelEvents.zig").ModelTokensChangedRange, event.ranges),
    } } });
}

/// ViewModelImpl.getVisibleRangesPlusViewportAboveBelow. The terminal layout
/// measures height in cells. Expand in view lines before mapping the wrapped
/// boundary columns back to the model. The caller owns the returned ranges.
pub fn getVisibleRangesPlusViewportAboveBelow(
    allocator: Allocator,
    lines: *view_model_lines.ProjectedViewModelLines,
    converter: ICoordinatesConverter,
    layout: *ViewLayout,
) ![]Range {
    const lines_around: usize = @intFromFloat(@max(20, @round(layout.viewport_height / layout.line_height)));
    var viewport = try layout.getLinesViewportData(allocator);
    defer viewport.deinit();
    const start = @max(1, viewport.data.completelyVisibleStartLineNumber -| lines_around);
    const end = @min(lines.getViewLineCount(), viewport.data.completelyVisibleEndLineNumber + lines_around);
    return toModelVisibleRanges(allocator, lines, converter, Range.init(
        start,
        lines.getLineMinColumn(start),
        end,
        lines.getLineMaxColumn(end),
    ));
}

fn toModelVisibleRanges(
    allocator: Allocator,
    lines: *view_model_lines.ProjectedViewModelLines,
    converter: ICoordinatesConverter,
    view_range: Range,
) ![]Range {
    const visible = converter.convertViewRangeToModelRange(converter.context, view_range);
    const hidden_areas = lines.getHiddenAreas();
    if (hidden_areas.len == 0) return allocator.dupe(Range, &.{visible});

    var result: std.ArrayList(Range) = .empty;
    errdefer result.deinit(allocator);
    var start = visible.getStartPosition();
    const end = visible.getEndPosition();
    for (hidden_areas) |hidden| {
        if (hidden.endLineNumber < start.lineNumber or hidden.startLineNumber > end.lineNumber) continue;
        if (start.lineNumber < hidden.startLineNumber) {
            const last = hidden.startLineNumber - 1;
            try result.append(allocator, Range.init(start.lineNumber, start.column, last, lines.model.getLineMaxColumn(last)));
        }
        start = Position.init(hidden.endLineNumber + 1, 1);
    }
    if (start.isBefore(end)) {
        try result.append(allocator, Range.init(start.lineNumber, start.column, end.lineNumber, end.column));
    }
    return result.toOwnedSlice(allocator);
}

/// ViewModelImpl.saveState/reduceRestoreState. This is shared by the terminal
/// code editor, whose concrete layout and projected lines are separately owned.
pub fn saveState(lines: *view_model_lines.ProjectedViewModelLines, converter: ICoordinatesConverter, layout: *ViewLayout) IViewState {
    const scroll_top = layout.getCurrentScrollTop();
    const first_view_line = layout.getLineNumberAtVerticalOffset(scroll_top);
    const first_position = converter.convertViewPositionToModelPosition(converter.context, Position.init(first_view_line, lines.getLineMinColumn(first_view_line)));
    return .{
        .scrollLeft = layout.getCurrentScrollLeft(),
        .firstPosition = first_position,
        .firstPositionDeltaTop = layout.getVerticalOffsetForLineNumber(first_view_line, false) - scroll_top,
    };
}

pub fn reduceRestoreState(model: *text_model.TextModel, converter: ICoordinatesConverter, layout: *ViewLayout, state: IViewState) @import("../editorCommon.zig").INewScrollPosition {
    const model_position = model.validatePosition(state.firstPosition);
    const view_position = converter.convertModelPositionToViewPosition(converter.context, model_position, .None, false, false);
    return .{
        .scrollLeft = state.scrollLeft,
        .scrollTop = layout.getVerticalOffsetForLineNumber(view_position.lineNumber, false) - state.firstPositionDeltaTop,
    };
}

/// Port of upstream `ViewportStart`: the viewport hint's view line and its
/// model tracked range. The tracked range follows edits while the hint is
/// valid, allowing unfocused split views to keep their first visible line.
pub const ViewportStart = struct {
    model: *text_model.TextModel,
    view_line_number: usize,
    is_valid: bool,
    model_tracked_range: ?u64,
    start_line_delta: f64,

    pub fn create(model: *text_model.TextModel) !ViewportStart {
        const model_tracked_range = try model.setTrackedRange(null, Range.init(1, 1, 1, 1), .NeverGrowsWhenTypingAtEdges);
        return .{
            .model = model,
            .view_line_number = 1,
            .is_valid = false,
            .model_tracked_range = model_tracked_range,
            .start_line_delta = 0,
        };
    }

    pub fn dispose(self: *ViewportStart) void {
        if (self.model_tracked_range) |id| self.model.removeTrackedRange(id);
        self.model_tracked_range = null;
    }

    pub fn update(
        self: *ViewportStart,
        converter: ICoordinatesConverter,
        line_min_column: usize,
        layout: IViewLayout,
        start_line_number: usize,
    ) void {
        const view_position = Position.init(start_line_number, line_min_column);
        const model_position = converter.convertViewPositionToModelPosition(converter.context, view_position);
        const range = Range.init(model_position.lineNumber, model_position.column, model_position.lineNumber, model_position.column);
        if (self.model.setTrackedRange(self.model_tracked_range, range, .NeverGrowsWhenTypingAtEdges) catch null) |id| {
            self.model_tracked_range = id;
        }
        const viewport_start_line_top = layout.getVerticalOffsetForLineNumber(start_line_number, false);
        const scroll_top = layout.getCurrentScrollTop();

        self.view_line_number = start_line_number;
        self.is_valid = true;
        self.start_line_delta = scroll_top - viewport_start_line_top;
    }

    pub fn invalidate(self: *ViewportStart) void {
        self.is_valid = false;
    }
};

/// Port of ViewModelImpl._captureStableViewport. The upstream method reads the
/// current ViewportStart hint instead of the layout's current first line.
pub fn captureStableViewport(
    viewport_start: *const ViewportStart,
    converter: ICoordinatesConverter,
    line_min_column: usize,
    layout: IViewLayout,
) StableViewport {
    if (viewport_start.is_valid and layout.getCurrentScrollTop() > 0) {
        const previous_viewport_start_view_position = Position.init(viewport_start.view_line_number, line_min_column);
        const previous_viewport_start_model_position = converter.convertViewPositionToModelPosition(
            converter.context,
            previous_viewport_start_view_position,
        );
        return .{
            .viewport_start_model_position = previous_viewport_start_model_position,
            .start_line_delta = viewport_start.start_line_delta,
        };
    }
    return .{ .viewport_start_model_position = null, .start_line_delta = 0 };
}

/// Port of StableViewport. `capture` is the terminal fallback for callers that
/// have not received a viewport hint yet; rendered views use
/// `captureStableViewport` above.
pub const StableViewport = struct {
    viewport_start_model_position: ?Position,
    start_line_delta: f64,

    pub fn capture(lines: *view_model_lines.ProjectedViewModelLines, converter: ICoordinatesConverter, layout: *ViewLayout) StableViewport {
        if (layout.getCurrentScrollTop() <= 0) return .{ .viewport_start_model_position = null, .start_line_delta = 0 };
        const state = saveState(lines, converter, layout);
        return .{ .viewport_start_model_position = state.firstPosition, .start_line_delta = -state.firstPositionDeltaTop };
    }

    pub fn recoverViewportStart(self: StableViewport, converter: ICoordinatesConverter, layout: *ViewLayout) void {
        const model_position = self.viewport_start_model_position orelse return;
        const view_position = converter.convertModelPositionToViewPosition(converter.context, model_position, .None, false, false);
        const view_position_top = layout.getVerticalOffsetForLineNumber(view_position.lineNumber, false);
        layout.setScrollPosition(.{ .scrollTop = view_position_top + self.start_line_delta }, true);
    }
};

pub const ViewModel = struct {
    allocator: Allocator,
    model: *text_model.TextModel,
    configuration: *const editor_configuration.IEditorConfiguration,
    lines: view_model_lines.ProjectedViewModelLines,
    converter: CoordinatesConverter,
    decorations: *view_model_decorations.ViewModelDecorations,
    lines_adapter: LinesAdapter,
    event_dispatcher: ViewModelEventDispatcher,
    view_model_registration: @import("../../../base/common/event.zig").SignalSubscription = undefined,
    tokens_listener: @import("../../../base/common/event.zig").SignalSubscription = undefined,
    selections: std.ArrayList(Selection),
    focus: bool = false,
    viewport: Viewport = Viewport.init(0, 0, 0, 0),
    viewport_start: ViewportStart = undefined,
    viewport_start_line: usize = 1,
    viewport_end_line: usize = 0,
    glyph_lanes: glyph_lanes.GlyphMarginLanesModel,
    layout: Layout,

    const LinesAdapter = struct {
        view_model: *ViewModel,
        scratch: []ModelDecoration = &.{},

        fn deinit(self: *LinesAdapter) void {
            if (self.scratch.len > 0) self.view_model.model.getAllocator().free(self.scratch);
            self.scratch = &.{};
        }

        fn getDecorationsInRange(
            context: *anyopaque,
            view_range: Range,
            owner_id: i32,
            filter_validation_decorations: bool,
            _: bool,
            only_minimap_decorations: bool,
            only_margin_decorations: bool,
        ) []const ModelDecoration {
            const self: *LinesAdapter = @ptrCast(@alignCast(context));
            if (self.scratch.len > 0) self.view_model.model.getAllocator().free(self.scratch);
            self.scratch = &.{};
            const converter = self.view_model.converter.interface();
            const model_range = converter.convertViewRangeToModelRange(converter.context, view_range);
            const model = self.view_model.model;
            self.scratch = model.getDecorationsInRange(
                model_range,
                @intCast(@max(owner_id, 0)),
                filter_validation_decorations,
                only_minimap_decorations,
                only_margin_decorations,
            ) catch return &.{};
            return self.scratch;
        }

        fn getViewLineMinColumn(context: *anyopaque, line_number: usize) usize {
            const self: *LinesAdapter = @ptrCast(@alignCast(context));
            return self.view_model.lines.getLineMinColumn(line_number);
        }

        fn getViewLineMaxColumn(context: *anyopaque, line_number: usize) usize {
            const self: *LinesAdapter = @ptrCast(@alignCast(context));
            return self.view_model.lines.getLineMaxColumn(line_number);
        }

        fn interface(self: *LinesAdapter) view_model_decorations.IViewModelLines {
            return .{
                .context = self,
                .getDecorationsInRange = getDecorationsInRange,
                .getViewLineMinColumn = getViewLineMinColumn,
                .getViewLineMaxColumn = getViewLineMaxColumn,
            };
        }
    };

    const Layout = struct {
        view_model: *ViewModel,
        max_line_width: f64 = 0,

        fn getScrollWidth(context: *anyopaque) f64 {
            _ = context;
            return 0;
        }
        fn getScrollHeight(context: *anyopaque) f64 {
            const self: *Layout = @ptrCast(@alignCast(context));
            return @as(f64, @floatFromInt(self.view_model.lines.getViewLineCount())) *
                self.view_model.lineHeight();
        }
        fn getCurrentViewport(context: *anyopaque) Viewport {
            const self: *Layout = @ptrCast(@alignCast(context));
            return self.view_model.viewport;
        }
        fn getCurrentScrollTop(context: *anyopaque) f64 {
            const self: *Layout = @ptrCast(@alignCast(context));
            return @floatFromInt(self.view_model.viewport.top);
        }
        fn getVerticalOffsetForLineNumber(context: *anyopaque, line_number: usize, _: bool) f64 {
            const self: *Layout = @ptrCast(@alignCast(context));
            return @as(f64, @floatFromInt(line_number -| 1)) * self.view_model.lineHeight();
        }
        fn getVerticalOffsetAfterLineNumber(context: *anyopaque, line_number: usize, _: bool) f64 {
            const self: *Layout = @ptrCast(@alignCast(context));
            return @as(f64, @floatFromInt(line_number)) * self.view_model.lineHeight();
        }
        fn getLineHeightForLineNumber(context: *anyopaque, _: usize) f64 {
            const self: *Layout = @ptrCast(@alignCast(context));
            return self.view_model.lineHeight();
        }
        fn setMaxLineWidth(context: *anyopaque, max_line_width: f64) void {
            const self: *Layout = @ptrCast(@alignCast(context));
            self.max_line_width = max_line_width;
        }
        fn setScrollPosition(
            context: *anyopaque,
            position: @import("../../../base/common/scrollable.zig").INewScrollPosition,
            _: @import("../editorCommon.zig").ScrollType,
        ) void {
            const self: *Layout = @ptrCast(@alignCast(context));
            if (position.scrollTop) |top| {
                self.view_model.viewport.top = @intFromFloat(@trunc(top));
            }
        }

        fn interface(self: *Layout) IViewLayout {
            return .{
                .context = self,
                .get_scroll_width = getScrollWidth,
                .get_scroll_height = getScrollHeight,
                .get_current_viewport = getCurrentViewport,
                .get_current_scroll_top = getCurrentScrollTop,
                .get_vertical_offset_for_line_number = getVerticalOffsetForLineNumber,
                .get_vertical_offset_after_line_number = getVerticalOffsetAfterLineNumber,
                .get_line_height_for_line_number = getLineHeightForLineNumber,
                .set_max_line_width = setMaxLineWidth,
                .set_scroll_position = setScrollPosition,
            };
        }
    };

    pub fn init(
        allocator: Allocator,
        editor_id: i32,
        configuration: *const editor_configuration.IEditorConfiguration,
        model: *text_model.TextModel,
        wrapping_column: usize,
    ) !*ViewModel {
        const self = try allocator.create(ViewModel);
        errdefer allocator.destroy(self);
        const tab_size = model.getOptions().tabSize;
        self.* = .{
            .allocator = allocator,
            .model = model,
            .configuration = configuration,
            .lines = try view_model_lines.ProjectedViewModelLines.initForEditor(
                allocator,
                @intCast(@max(editor_id, 0)),
                model,
                wrapping_column,
                tab_size,
                .Same,
                .normal,
            ),
            .converter = undefined,
            .decorations = undefined,
            .glyph_lanes = try glyph_lanes.GlyphMarginLanesModel.init(allocator, model.getLineCount()),
            .lines_adapter = undefined,
            .event_dispatcher = ViewModelEventDispatcher.init(allocator),
            .selections = .empty,
            .layout = undefined,
            .viewport_start = undefined,
        };
        errdefer {
            self.lines.deinit();
            self.glyph_lanes.deinit();
            self.event_dispatcher.deinit();
            self.selections.deinit(self.allocator);
        }
        self.converter = CoordinatesConverter.init(&self.lines);
        self.lines_adapter = .{ .view_model = self };
        const filter_validation = if (self.configuration.options) |options|
            editor_options.filterValidationDecorations(options)
        else
            self.configuration.is_simple_widget;
        const filter_font = if (self.configuration.options) |options|
            editor_options.filterFontDecorations(options)
        else
            false;
        self.decorations = try view_model_decorations.ViewModelDecorations.create(
            allocator,
            editor_id,
            model,
            filter_validation,
            filter_font,
            self.lines_adapter.interface(),
            self.converter.interface(),
        );
        self.layout = .{ .view_model = self };
        errdefer self.decorations.destroy();
        self.viewport_start = try ViewportStart.create(model);
        errdefer self.viewport_start.dispose();
        self.tokens_listener = try model.listenDidChangeTokens(self, tokensChanged);
        errdefer self.tokens_listener.dispose();
        self.view_model_registration = try model.registerViewModel(self, onModelContentChanged);
        self.updateGlyphMarginLanes();
        return self;
    }

    fn tokensChanged(event: ModelTokensChangedEvent, self: *ViewModel) !void {
        try onModelTokensChanged(self.model, self.converter.interface(), &self.event_dispatcher, event);
    }

    pub fn deinit(self: *ViewModel) void {
        self.view_model_registration.dispose();
        self.tokens_listener.dispose();
        self.viewport_start.dispose();
        self.decorations.destroy();
        self.lines_adapter.deinit();
        self.lines.deinit();
        self.glyph_lanes.deinit();
        self.event_dispatcher.deinit();
        self.selections.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn overviewDecorations(context: *anyopaque, allocator: Allocator) ![]view_model.OverviewDecoration {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return getAllOverviewRulerDecorations(self.model, self.converter.interface(), allocator, 0);
    }

    pub fn interface(self: *ViewModel) IViewModel {
        return .{
            .context = self,
            .view_layout = self.layout.interface(),
            .coordinates_converter = self.converter.interface(),
            .get_all_overview_ruler_decorations = overviewDecorations,
            .add_view_event_handler = addViewEventHandlerFn,
            .remove_view_event_handler = removeViewEventHandlerFn,
            .get_selections = getSelectionsFn,
            .set_focus = setFocusFn,
            .set_viewport = setViewportInterface,
            .getLineMinColumn = getLineMinColumnFn,
            .getLineMaxColumn = getLineMaxColumnFn,
            .getLineCount = getLineCountFn,
            .getLineLength = getLineLengthFn,
            .getViewportViewLineRenderingData = getViewportViewLineRenderingDataFn,
            .getViewLineContinuesWithWrappedLine = getViewLineContinuesWithWrappedLineFn,
            .getDecorationsInViewport = getDecorationsInViewportFn,
            .getIndentSize = getIndentSizeFn,
            .getActiveIndentGuide = getActiveIndentGuideFn,
            .getLinesIndentGuides = getLinesIndentGuidesFn,
            .getBracketGuidesInRangeByLine = getBracketGuidesInRangeByLineFn,
        };
    }

    fn onModelContentChanged(event: InternalModelContentChangeEvent, self: *ViewModel) anyerror!void {
        try self.lines.applyRawChanges(&event.rawContentChangedEvent);
        self.decorations.onLineMappingChanged();
        self.decorations.onModelDecorationsChanged();
        self.updateGlyphMarginLanes();

        // The terminal view dispatches a conservative full flush/token change;
        // parts re-render the small viewport window.
        const collector = self.event_dispatcher.beginEmitViewEvents();
        collector.emitViewEvent(.{ .ViewFlushed = .{} }) catch {};
        collector.emitViewEvent(.{ .ViewLineMappingChanged = .{} }) catch {};
        collector.emitViewEvent(.{ .ViewLinesChanged = .{
            .fromLineNumber = 1,
            .count = self.lines.getViewLineCount(),
        } }) catch {};
        collector.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) }) catch {};
        var token_ranges = [_]view_events.ViewTokensChangedRange{.{
            .fromLineNumber = 1,
            .toLineNumber = self.lines.getViewLineCount(),
        }};
        collector.emitViewEvent(.{ .ViewTokensChanged = .{ .ranges = &token_ranges } }) catch {};
        self.event_dispatcher.endEmitViewEvents();

        const viewport_start_was_valid = self.viewport_start.is_valid;
        self.viewport_start.invalidate();
        if (!self.focus and self.model.getAttachedEditorCount() >= 2 and viewport_start_was_valid) {
            if (self.viewport_start.model_tracked_range) |range_id| {
                if (self.model.getTrackedRange(range_id)) |model_range| {
                    const converter = self.converter.interface();
                    const view_position = converter.convertModelPositionToViewPosition(
                        converter.context,
                        model_range.getStartPosition(),
                        .None,
                        false,
                        false,
                    );
                    const view_layout = self.layout.interface();
                    const view_position_top = view_layout.getVerticalOffsetForLineNumber(view_position.lineNumber, false);
                    view_layout.setScrollPosition(
                        .{ .scrollTop = view_position_top + self.viewport_start.start_line_delta },
                        .Immediate,
                    );
                }
            }
        }
    }

    /// Recomputes the glyph-margin lanes from model decorations that carry
    /// `glyphMargin` options. The terminal model uses the full document rather
    /// than a viewport window because the lane model is tiny.
    pub fn updateGlyphMarginLanes(self: *ViewModel) void {
        self.glyph_lanes.reset(self.model.getLineCount()) catch return;
        const line_count = self.model.getLineCount();
        if (line_count == 0) return;
        const all = self.model.getDecorationsInRange(
            Range.init(1, 1, line_count, self.model.getLineMaxColumn(line_count)),
            0,
            false,
            false,
            false,
        ) catch return;
        defer self.model.getAllocator().free(all);

        const converter = self.converter.interface();
        for (all) |decoration| {
            const glyph_options = decoration.options.glyphMargin orelse continue;
            const view_range = converter.convertModelRangeToViewRange(converter.context, decoration.range, .None);
            self.glyph_lanes.push(glyph_options.position, view_range, glyph_options.persistLane orelse false);
        }
    }

    pub fn getGlyphLanesAtLine(self: *ViewModel, allocator: Allocator, line_number: usize) ![]@import("../model.zig").GlyphMarginLane {
        return self.glyph_lanes.getLanesAtLine(allocator, line_number);
    }

    pub fn requiredGlyphLanes(self: *const ViewModel) usize {
        return self.glyph_lanes.requiredLanes();
    }

    pub fn addViewEventHandler(self: *ViewModel, handler: *ViewEventHandler) void {
        self.event_dispatcher.addViewEventHandler(handler);
    }

    pub fn removeViewEventHandler(self: *ViewModel, handler: *ViewEventHandler) void {
        self.event_dispatcher.removeViewEventHandler(handler);
    }

    fn addViewEventHandlerFn(context: *anyopaque, handler: *anyopaque) void {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        self.addViewEventHandler(@ptrCast(@alignCast(handler)));
    }

    fn removeViewEventHandlerFn(context: *anyopaque, handler: *anyopaque) void {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        self.removeViewEventHandler(@ptrCast(@alignCast(handler)));
    }

    pub fn lineHeight(self: *const ViewModel) f64 {
        const options = self.configuration.options orelse return 19;
        const height = options.get(.lineHeight);
        return if (height > 0) height else 19;
    }

    pub fn setSelections(self: *ViewModel, selections: []const Selection) !void {
        self.selections.clearRetainingCapacity();
        try self.selections.appendSlice(self.allocator, selections);

        const converter = self.converter.interface();
        var model_selections: std.ArrayList(Selection) = .empty;
        defer model_selections.deinit(self.allocator);
        for (selections) |selection| {
            const start = converter.convertViewPositionToModelPosition(converter.context, Position.init(selection.startLineNumber, selection.startColumn));
            const end = converter.convertViewPositionToModelPosition(converter.context, Position.init(selection.endLineNumber, selection.endColumn));
            try model_selections.append(self.allocator, Selection.init(start.lineNumber, start.column, end.lineNumber, end.column));
        }

        self.event_dispatcher.emitSingleViewEvent(.{ .ViewCursorStateChanged = .{
            .selections = self.selections.items,
            .modelSelections = model_selections.items,
            .reason = .Explicit,
        } });
    }

    pub fn getSelections(self: *const ViewModel) []const Selection {
        return self.selections.items;
    }

    pub fn setFocus(self: *ViewModel, focused: bool) void {
        self.focus = focused;
        self.event_dispatcher.emitSingleViewEvent(.{ .ViewFocusChanged = .{ .isFocused = focused } });
    }

    pub fn hasFocus(self: *const ViewModel) bool {
        return self.focus;
    }

    pub fn setViewport(self: *ViewModel, start_line: usize, end_line: usize, centered_line: usize, viewport: Viewport) void {
        _ = centered_line;
        self.viewport = viewport;
        self.viewport_start_line = start_line;
        self.viewport_end_line = end_line;
        self.viewport_start.update(
            self.converter.interface(),
            self.lines.getLineMinColumn(start_line),
            self.layout.interface(),
            start_line,
        );
    }

    pub fn viewportStartLine(self: *const ViewModel) usize {
        return self.viewport_start_line;
    }

    pub fn getViewLineData(self: *ViewModel, line_number: usize) !ViewLineData {
        return self.lines.getViewLineData(line_number);
    }

    fn getSelectionsFn(context: *anyopaque) []const Selection {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.selections.items;
    }

    fn setFocusFn(context: *anyopaque, focused: bool) void {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        self.setFocus(focused);
    }

    fn setViewportInterface(context: *anyopaque, start_line: usize, end_line: usize, centered_line: usize) void {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        self.setViewport(start_line, end_line, centered_line, self.viewport);
    }

    fn getLineMinColumnFn(context: *anyopaque, line_number: usize) usize {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.lines.getLineMinColumn(line_number);
    }

    fn getLineMaxColumnFn(context: *anyopaque, line_number: usize) usize {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.lines.getLineMaxColumn(line_number);
    }

    fn getLineCountFn(context: *anyopaque) usize {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.lines.getViewLineCount();
    }

    fn getLineLengthFn(context: *anyopaque, line_number: usize) usize {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.lines.getLineMaxColumn(line_number) - 1;
    }

    fn getViewportViewLineRenderingDataFn(context: *anyopaque, visible_range: Range, line_number: usize) anyerror!ViewLineRenderingData {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        const data = try self.lines.getViewLineData(line_number);

        var inline_decorations: []const @import("./inlineDecorations.zig").InlineDecoration = &.{};
        var has_variable_fonts = false;
        if (self.decorations.getDecorationsViewportData(visible_range) catch null) |collection| {
            const line_index = line_number -| visible_range.startLineNumber;
            if (line_index < collection.inlineDecorations.len) {
                inline_decorations = collection.inlineDecorations[line_index];
            }
            if (line_index < collection.hasVariableFonts.len) {
                has_variable_fonts = collection.hasVariableFonts[line_index];
            }
        }

        return ViewLineRenderingData.init(
            data.minColumn,
            data.maxColumn,
            data.content,
            data.continuesWithWrappedLine,
            self.model.mightContainRTL(),
            self.model.mightContainNonBasicASCII(),
            data.tokens,
            inline_decorations,
            self.model.getOptions().tabSize,
            data.startVisibleColumn,
            TextDirection.LTR,
            has_variable_fonts,
        );
    }

    fn getViewLineContinuesWithWrappedLineFn(context: *anyopaque, line_number: usize) bool {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        const data = self.lines.getViewLineData(line_number) catch return false;
        return data.continuesWithWrappedLine;
    }

    fn getDecorationsInViewportFn(context: *anyopaque, view_range: Range, allocator: Allocator) anyerror![]ViewModelDecoration {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        const converter = self.converter.interface();
        const model_range = converter.convertViewRangeToModelRange(converter.context, view_range);
        const model_decorations = try self.model.getDecorationsInRange(model_range, 0, false, false, false);
        defer self.model.getAllocator().free(model_decorations);

        const result = try allocator.alloc(ViewModelDecoration, model_decorations.len);
        errdefer allocator.free(result);
        for (model_decorations, 0..) |decoration, index| {
            result[index] = .{
                .range = converter.convertModelRangeToViewRange(converter.context, decoration.range, .None),
                .options = decoration.options,
            };
        }
        return result;
    }

    fn getIndentSizeFn(context: *anyopaque) usize {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.model.getOptions().indentSize;
    }

    fn getActiveIndentGuideFn(context: *anyopaque, line_number: usize, min_line_number: usize, max_line_number: usize) anyerror!IActiveIndentGuideInfo {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.lines.getActiveIndentGuide(line_number, min_line_number, max_line_number);
    }

    fn getLinesIndentGuidesFn(context: *anyopaque, start_line_number: usize, end_line_number: usize, allocator: Allocator) anyerror![]usize {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.lines.getViewLinesIndentGuides(allocator, start_line_number, end_line_number);
    }

    fn getBracketGuidesInRangeByLineFn(
        context: *anyopaque,
        start_line_number: usize,
        end_line_number: usize,
        active_position: ?Position,
        options: BracketGuideOptions,
        allocator: Allocator,
    ) anyerror![]LineGuides {
        const self: *ViewModel = @ptrCast(@alignCast(context));
        return self.lines.getViewLinesBracketGuides(
            allocator,
            start_line_number,
            end_line_number,
            active_position,
            options,
        );
    }
};
