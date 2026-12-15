// Port of the terminal subset of
// `src/vs/editor/common/viewLayout/viewLayout.ts`.
//
// Terminal adaptation: the scroll offset is measured in whole view lines
// instead of pixels (uniform line height 1), because a cell grid cannot paint
// sub-line scroll offsets. Padding and scroll-beyond-last-line/column are
// expressed in cells through `configure`; the dimension validation, clamping,
// viewport-data computation and `onDidScroll` event flow follow upstream;
// smooth scrolling is applied immediately by the local `Scrollable` port.
const std = @import("std");
const Allocator = std.mem.Allocator;

const lines_layout_mod = @import("./linesLayout.zig");
const view_model = @import("../viewModel.zig");
const scrollable_mod = @import("../../../base/common/scrollable.zig");
const event = @import("../../../base/common/event.zig");
const ContentSizeChangedEvent = @import("../viewModelEventDispatcher.zig").ContentSizeChangedEvent;
const editor_common = @import("../editorCommon.zig");

const LinesLayout = lines_layout_mod.LinesLayout;
const LinesViewportData = lines_layout_mod.LinesViewportData;
const Scrollable = scrollable_mod.Scrollable;
const ScrollEvent = scrollable_mod.ScrollEvent;
const INewScrollPosition = scrollable_mod.INewScrollPosition;
const IScrollPosition = scrollable_mod.IScrollPosition;
const Viewport = view_model.Viewport;
const IPartialViewLinesViewportData = view_model.IPartialViewLinesViewportData;

/// Port of upstream `ViewLayout`, line-granular. One instance owns the vertical
/// scroll state of one editor and emits `ScrollEvent`s when it changes.
pub const ViewLayout = struct {
    allocator: Allocator,
    lines_layout: LinesLayout,
    scrollable: Scrollable,
    viewport_width: f64 = 0,
    viewport_height: f64 = 0,
    max_line_width: f64 = 0,
    overlay_min_width: f64 = 0,
    viewport_wrapping: bool = false,
    horizontal_scrollbar_enabled: bool = false,
    horizontal_scrollbar_height: usize = 0,
    content_width: f64 = 0,
    content_height: f64 = 0,
    /// Port of the upstream `ViewLayout` configuration read by
    /// `_getContentHeight`/`_getContentWidth`. One row is one cell in the
    /// terminal, so the line height is always 1.
    scroll_beyond_last_line: bool = true,
    scroll_beyond_last_column: i32 = 5,
    line_height: f64 = 1,
    padding_top: f64 = 0,
    padding_bottom: f64 = 0,
    on_did_content_size_change: event.Emitter(ContentSizeChangedEvent),

    pub fn init(allocator: Allocator, line_count: usize, width: usize, height: usize) !ViewLayout {
        var lines_layout = try LinesLayout.init(allocator, @max(line_count, 1), 1, 0, 0, &.{});
        errdefer lines_layout.deinit();

        var scrollable = try Scrollable.init(allocator, true);
        errdefer scrollable.deinit();

        var self = ViewLayout{
            .allocator = allocator,
            .lines_layout = lines_layout,
            .scrollable = scrollable,
            .on_did_content_size_change = .init(allocator),
            .viewport_width = @floatFromInt(@max(width, 1)),
            .viewport_height = @floatFromInt(@max(height, 1)),
        };
        self.applyDimensions(false);
        return self;
    }

    pub fn deinit(self: *ViewLayout) void {
        self.on_did_content_size_change.deinit();
        self.scrollable.deinit();
        self.lines_layout.deinit();
    }

    pub fn onDidScroll(self: *ViewLayout) *event.Emitter(ScrollEvent) {
        return &self.scrollable.on_scroll;
    }

    /// Updates the viewport size and revalidates the scroll height. The
    /// scroll position is clamped by `Scrollable`, like upstream's
    /// `setScrollDimensions`.
    pub fn setViewport(self: *ViewLayout, width: usize, height: usize) void {
        self.viewport_width = @floatFromInt(@max(width, 1));
        self.viewport_height = @floatFromInt(@max(height, 1));
        self.applyDimensions(true);
    }

    /// Port of the configuration-dependent part of upstream `ViewLayout`.
    /// `LinesLayout` owns the padding offsets; this object owns the
    /// scroll-beyond geometry.
    pub fn configure(
        self: *ViewLayout,
        scroll_beyond_last_line: bool,
        scroll_beyond_last_column: i32,
        padding_top: f64,
        padding_bottom: f64,
    ) void {
        self.scroll_beyond_last_line = scroll_beyond_last_line;
        self.scroll_beyond_last_column = @max(scroll_beyond_last_column, 0);
        self.padding_top = @max(padding_top, 0);
        self.padding_bottom = @max(padding_bottom, 0);
        self.lines_layout.setPadding(self.padding_top, self.padding_bottom);
        self.applyDimensions(true);
    }

    /// Updates the content height after a line-count change.
    pub fn onHeightMaybeChanged(self: *ViewLayout) void {
        self.applyDimensions(true);
    }

    /// The browser overlays its horizontal scrollbar. A terminal cannot
    /// layer a translucent slider on text, so reserve one row when needed.
    pub fn configureHorizontalScrollbar(self: *ViewLayout, enabled: bool) void {
        if (self.horizontal_scrollbar_enabled == enabled) return;
        self.horizontal_scrollbar_enabled = enabled;
        self.applyDimensions(true);
    }

    pub fn setViewportWrapping(self: *ViewLayout, enabled: bool) void {
        if (self.viewport_wrapping == enabled) return;
        self.viewport_wrapping = enabled;
        self.applyDimensions(true);
    }

    fn applyDimensions(self: *ViewLayout, use_raw_scroll_positions: bool) void {
        const lines_total = self.lines_layout.getLinesTotalHeight() catch @as(f64, @floatFromInt(self.lines_layout.getLineCount()));
        // Upstream _computeContentWidth: viewport wrapping does not add
        // scrollBeyondLastColumn (nor the terminal's already-reserved ruler).
        const extra_horizontal: f64 = @floatFromInt(self.scroll_beyond_last_column);
        const content_width = if (self.viewport_wrapping)
            self.max_line_width
        else
            @max(@max(self.max_line_width + extra_horizontal, self.lines_layout.getWhitespaceMinWidth()), self.overlay_min_width);
        self.horizontal_scrollbar_height = @intFromBool(self.horizontal_scrollbar_enabled and
            self.viewport_width >= 2 and self.viewport_height >= 2 and content_width > self.viewport_width);
        const viewport_height = self.viewport_height - @as(f64, @floatFromInt(self.horizontal_scrollbar_height));
        // Upstream `_getContentHeight`: the viewport remainder below the last
        // line is scrollable so the last line can reach the top.
        const content_height = if (self.scroll_beyond_last_line)
            lines_total + @max(0, viewport_height - self.line_height - self.padding_bottom)
        else
            lines_total;
        const change = ContentSizeChangedEvent.init(self.content_width, self.content_height, content_width, content_height);
        self.content_width = content_width;
        self.content_height = content_height;
        self.scrollable.setScrollDimensions(.{
            .width = self.viewport_width,
            .height = viewport_height,
            .scrollWidth = @max(self.viewport_width, content_width),
            .scrollHeight = @max(viewport_height, content_height),
        }, use_raw_scroll_positions);
        if (!change.isNoOp()) self.on_did_content_size_change.fire(change) catch {};
    }

    pub fn setMaxLineWidth(self: *ViewLayout, max_line_width: f64) void {
        if (self.max_line_width == max_line_width) return;
        self.max_line_width = max_line_width;
        self.applyDimensions(true);
    }

    pub fn getMaxLineWidth(self: *const ViewLayout) f64 {
        return self.max_line_width;
    }

    /// Upstream `_overlayWidgetsMinWidth` input to the content width.
    pub fn setOverlayMinWidth(self: *ViewLayout, width: usize) void {
        const value: f64 = @floatFromInt(width);
        if (self.overlay_min_width == value) return;
        self.overlay_min_width = value;
        self.applyDimensions(true);
    }

    pub fn setScrollPosition(self: *ViewLayout, position: INewScrollPosition, immediate: bool) void {
        if (immediate) {
            self.scrollable.setScrollPositionNow(position);
        } else {
            self.scrollable.setScrollPositionSmooth(position);
        }
    }

    pub fn setScrollPositionNow(self: *ViewLayout, position: INewScrollPosition) void {
        self.scrollable.setScrollPositionNow(position);
    }

    pub fn setScrollPositionSmooth(self: *ViewLayout, position: INewScrollPosition) void {
        self.scrollable.setScrollPositionSmooth(position);
    }

    pub fn deltaScrollNow(self: *ViewLayout, delta_scroll_left: f64, delta_scroll_top: f64) void {
        const current = self.scrollable.getCurrentScrollPosition();
        self.scrollable.setScrollPositionNow(.{
            .scrollLeft = current.scrollLeft + delta_scroll_left,
            .scrollTop = current.scrollTop + delta_scroll_top,
        });
    }

    pub fn validateScrollPosition(self: *const ViewLayout, position: INewScrollPosition) IScrollPosition {
        return self.scrollable.validateScrollPosition(position);
    }

    pub fn getCurrentScrollTop(self: *const ViewLayout) f64 {
        return self.scrollable.getCurrentScrollPosition().scrollTop;
    }

    pub fn getCurrentScrollLeft(self: *const ViewLayout) f64 {
        return self.scrollable.getCurrentScrollPosition().scrollLeft;
    }

    pub fn getCurrentViewport(self: *const ViewLayout) Viewport {
        const dimensions = self.scrollable.getScrollDimensions();
        const position = self.scrollable.getCurrentScrollPosition();
        return Viewport.init(position.scrollTop, position.scrollLeft, dimensions.width, dimensions.height);
    }

    /// Terminal adaptation of upstream's concrete-native `IViewLayout`:
    /// expose the layout through the same interface the browser ViewModel
    /// consumes.
    pub fn interface(self: *ViewLayout) view_model.IViewLayout {
        return .{
            .context = self,
            .get_whitespaces = interfaceGetWhitespaces,
            .get_scroll_width = interfaceGetScrollWidth,
            .get_scroll_height = interfaceGetScrollHeight,
            .get_current_viewport = interfaceGetCurrentViewport,
            .get_current_scroll_top = interfaceGetCurrentScrollTop,
            .get_vertical_offset_for_line_number = interfaceGetVerticalOffsetForLineNumber,
            .get_vertical_offset_after_line_number = interfaceGetVerticalOffsetAfterLineNumber,
            .get_line_height_for_line_number = interfaceGetLineHeightForLineNumber,
            .set_max_line_width = interfaceSetMaxLineWidth,
            .set_overlay_min_width = interfaceSetOverlayMinWidth,
            .set_scroll_position = interfaceSetScrollPosition,
            .validate_scroll_position = interfaceValidateScrollPosition,
        };
    }

    fn interfaceGetWhitespaces(context: *anyopaque, allocator: Allocator) anyerror![]view_model.IEditorWhitespace {
        const self: *ViewLayout = @ptrCast(@alignCast(context));
        return self.getWhitespaces(allocator);
    }
    fn interfaceGetScrollWidth(context: *anyopaque) f64 {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).getScrollWidth();
    }
    fn interfaceGetScrollHeight(context: *anyopaque) f64 {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).getScrollHeight();
    }
    fn interfaceGetCurrentViewport(context: *anyopaque) Viewport {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).getCurrentViewport();
    }
    fn interfaceGetCurrentScrollTop(context: *anyopaque) f64 {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).getCurrentScrollTop();
    }
    fn interfaceGetVerticalOffsetForLineNumber(context: *anyopaque, line_number: usize, include_view_zones: bool) f64 {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).getVerticalOffsetForLineNumber(line_number, include_view_zones);
    }
    fn interfaceGetVerticalOffsetAfterLineNumber(context: *anyopaque, line_number: usize, include_view_zones: bool) f64 {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).getVerticalOffsetAfterLineNumber(line_number, include_view_zones);
    }
    fn interfaceGetLineHeightForLineNumber(context: *anyopaque, line_number: usize) f64 {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).getLineHeightForLineNumber(line_number);
    }
    fn interfaceSetMaxLineWidth(context: *anyopaque, max_line_width: f64) void {
        @as(*ViewLayout, @ptrCast(@alignCast(context))).setMaxLineWidth(max_line_width);
    }
    fn interfaceSetOverlayMinWidth(context: *anyopaque, width: usize) void {
        @as(*ViewLayout, @ptrCast(@alignCast(context))).setOverlayMinWidth(width);
    }
    fn interfaceSetScrollPosition(context: *anyopaque, position: scrollable_mod.INewScrollPosition, scroll_type: editor_common.ScrollType) void {
        @as(*ViewLayout, @ptrCast(@alignCast(context))).setScrollPosition(position, scroll_type == .Immediate);
    }
    fn interfaceValidateScrollPosition(context: *anyopaque, position: scrollable_mod.INewScrollPosition) scrollable_mod.IScrollPosition {
        return @as(*ViewLayout, @ptrCast(@alignCast(context))).validateScrollPosition(position);
    }

    pub fn getContentWidth(self: *const ViewLayout) f64 {
        return self.content_width;
    }

    pub fn getContentHeight(self: *const ViewLayout) f64 {
        return self.content_height;
    }

    pub fn onDidContentSizeChange(self: *ViewLayout) *event.Emitter(ContentSizeChangedEvent) {
        return &self.on_did_content_size_change;
    }

    pub fn getScrollWidth(self: *const ViewLayout) f64 {
        return self.scrollable.getScrollDimensions().scrollWidth;
    }

    pub fn getScrollHeight(self: *const ViewLayout) f64 {
        return self.scrollable.getScrollDimensions().scrollHeight;
    }

    /// The visible viewport as upstream `IPartialViewLinesViewportData`
    /// (relative offsets are owned by the returned value).
    pub fn getLinesViewportData(self: *ViewLayout, allocator: Allocator) !LinesViewportData {
        const viewport = self.getCurrentViewport();
        const top = @as(f64, @floatFromInt(viewport.top));
        const bottom = top + @as(f64, @floatFromInt(viewport.height));
        return self.lines_layout.getLinesViewportData(allocator, top, bottom);
    }

    pub fn getLinesViewportDataAtScrollTop(self: *ViewLayout, allocator: Allocator, scroll_top: f64) !LinesViewportData {
        const dimensions = self.scrollable.getScrollDimensions();
        var top = scroll_top;
        if (top + dimensions.height > dimensions.scrollHeight) top = dimensions.scrollHeight - dimensions.height;
        if (top < 0) top = 0;
        return self.lines_layout.getLinesViewportData(allocator, top, top + dimensions.height);
    }

    /// Upstream whitespace transaction. Commit layout changes before notifying
    /// the view model, including the new scroll dimensions.
    pub fn changeWhitespace(
        self: *ViewLayout,
        context: anytype,
        comptime callback: fn (@TypeOf(context), view_model.IWhitespaceChangeAccessor) anyerror!void,
    ) !bool {
        const had_change = self.lines_layout.changeWhitespace(context, callback) catch |err| {
            // A fallible Zig callback may leave successfully queued changes.
            self.onHeightMaybeChanged();
            return err;
        };
        if (had_change) self.onHeightMaybeChanged();
        return had_change;
    }

    pub fn getWhitespaceAtVerticalOffset(self: *ViewLayout, vertical_offset: f64) !?view_model.IViewWhitespaceViewportData {
        return self.lines_layout.getWhitespaceAtVerticalOffset(vertical_offset);
    }

    pub fn getWhitespaceViewportData(self: *ViewLayout, allocator: Allocator) ![]view_model.IViewWhitespaceViewportData {
        const viewport = self.getCurrentViewport();
        const top: f64 = @floatFromInt(viewport.top);
        return self.lines_layout.getWhitespaceViewportData(allocator, top, top + @as(f64, @floatFromInt(viewport.height)));
    }

    pub fn getWhitespaces(self: *const ViewLayout, allocator: Allocator) ![]view_model.IEditorWhitespace {
        return self.lines_layout.getWhitespaces(allocator);
    }

    pub fn getVerticalOffsetForLineNumber(self: *ViewLayout, line_number: usize, include_view_zones: bool) f64 {
        return self.lines_layout.getVerticalOffsetForLineNumber(line_number, include_view_zones) catch @floatFromInt(line_number -| 1);
    }

    pub fn getVerticalOffsetAfterLineNumber(self: *ViewLayout, line_number: usize, include_view_zones: bool) f64 {
        return self.lines_layout.getVerticalOffsetAfterLineNumber(line_number, include_view_zones) catch @floatFromInt(line_number);
    }

    pub fn getLineHeightForLineNumber(self: *ViewLayout, line_number: usize) f64 {
        _ = self;
        _ = line_number;
        return 1;
    }

    pub fn viewLineAtViewportRow(self: *ViewLayout, row: usize) ?usize {
        if (row >= @as(usize, @intCast(self.getCurrentViewport().height))) return null;
        const offset = self.getCurrentScrollTop() + @as(f64, @floatFromInt(row));
        const line = self.getLineNumberAtVerticalOffset(offset);
        const line_offset = self.getVerticalOffsetForLineNumber(line, false);
        if (offset < line_offset or offset >= line_offset + self.getLineHeightForLineNumber(line)) return null;
        return line;
    }

    pub fn getLineNumberAtVerticalOffset(self: *ViewLayout, vertical_offset: f64) usize {
        return self.lines_layout.getLineNumberAtOrAfterVerticalOffset(vertical_offset) catch 1;
    }

    pub fn hasPendingScrollAnimation(self: *const ViewLayout) bool {
        return self.scrollable.hasPendingScrollAnimation();
    }

    pub fn getLineCount(self: *const ViewLayout) usize {
        return self.lines_layout.getLineCount();
    }

    // --- begin view event equivalents

    pub fn onFlushed(self: *ViewLayout, line_count: usize) void {
        const clamped = @max(line_count, 1);
        if (self.lines_layout.getLineCount() == clamped) return;
        self.lines_layout.onFlushed(clamped, &.{}) catch return;
        self.onHeightMaybeChanged();
    }

    pub fn onLinesInserted(self: *ViewLayout, from_line_number: usize, to_line_number: usize) void {
        self.lines_layout.onLinesInserted(from_line_number, to_line_number) catch return;
        self.onHeightMaybeChanged();
    }

    pub fn onLinesDeleted(self: *ViewLayout, from_line_number: usize, to_line_number: usize) void {
        self.lines_layout.onLinesDeleted(from_line_number, to_line_number) catch return;
        self.onHeightMaybeChanged();
    }

    // --- end view event equivalents
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "view layout: dimensions, clamping and scroll events" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 100, 80, 20);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);

    try testing.expectEqual(@as(f64, 0), layout.getCurrentScrollTop());
    try testing.expectEqual(@as(f64, 100), layout.getScrollHeight());

    layout.setScrollPositionNow(.{ .scrollTop = 50 });
    try testing.expectEqual(@as(f64, 50), layout.getCurrentScrollTop());

    // 100 lines - 20 viewport rows = 80 is the last valid first-line offset.
    layout.setScrollPositionNow(.{ .scrollTop = 1000 });
    try testing.expectEqual(@as(f64, 80), layout.getCurrentScrollTop());

    layout.setScrollPositionNow(.{ .scrollTop = -5 });
    try testing.expectEqual(@as(f64, 0), layout.getCurrentScrollTop());
}

test "view layout: scrollBeyondLastLine lets the last line reach the top" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 100, 80, 20);
    defer layout.deinit();
    layout.configure(true, 0, 0, 0);

    // 100 lines + (20 viewport rows - 1) of trailing scroll space.
    try testing.expectEqual(@as(f64, 119), layout.getScrollHeight());
    layout.setScrollPositionNow(.{ .scrollTop = 1000 });
    try testing.expectEqual(@as(f64, 99), layout.getCurrentScrollTop());

    layout.configure(false, 0, 0, 0);
    try testing.expectEqual(@as(f64, 100), layout.getScrollHeight());
    try testing.expectEqual(@as(f64, 80), layout.getCurrentScrollTop());
}

test "view layout: padding and scrollBeyondLastColumn extend content" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 4, 80, 20);
    defer layout.deinit();
    layout.configure(true, 5, 2, 3);

    // Padding belongs to LinesLayout (4 + 5); the viewport remainder below
    // the last line is 20 - 1 - 3 = 16 rows.
    try testing.expectEqual(@as(f64, 25), layout.getScrollHeight());
    try testing.expectEqual(@as(f64, 2), layout.getVerticalOffsetForLineNumber(1, false));

    layout.setMaxLineWidth(12);
    // max line width + scrollBeyondLastColumn * one cell.
    try testing.expectEqual(@as(f64, 17), layout.getContentWidth());
    try testing.expectEqual(@as(f64, 80), layout.getScrollWidth());
}

test "view layout: short documents clamp to the first line and report the viewport height" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 4, 80, 20);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);

    try testing.expectEqual(@as(f64, 20), layout.getScrollHeight());
    layout.setScrollPositionNow(.{ .scrollTop = 5 });
    try testing.expectEqual(@as(f64, 0), layout.getCurrentScrollTop());
}

test "view layout: viewport data covers the visible lines" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 100, 80, 20);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);

    layout.setScrollPositionNow(.{ .scrollTop = 10 });
    var data = try layout.getLinesViewportData(allocator);
    defer data.deinit();

    try testing.expectEqual(@as(usize, 11), data.data.startLineNumber);
    try testing.expectEqual(@as(usize, 30), data.data.endLineNumber);
    // `LinesLayout` reports absolute line offsets (bigNumbersDelta is only
    // used to keep large documents exact), like upstream viewport data.
    try testing.expectEqual(@as(f64, 10), data.data.relativeVerticalOffset[0]);
    try testing.expectEqual(@as(f64, 29), data.data.relativeVerticalOffset[19]);
    try testing.expectEqual(@as(f64, 1), data.data.lineHeight);
}

test "view layout: line insert/delete keeps the scroll position valid" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 100, 80, 20);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);

    layout.setScrollPositionNow(.{ .scrollTop = 80 });
    layout.onLinesDeleted(1, 90);
    // 10 lines remain; the viewport clamps back to the first line.
    try testing.expectEqual(@as(f64, 0), layout.getCurrentScrollTop());
    try testing.expectEqual(@as(f64, 20), layout.getScrollHeight());

    layout.onLinesInserted(1, 100);
    try testing.expectEqual(@as(f64, 110), layout.getScrollHeight());
    layout.onFlushed(5);
    try testing.expectEqual(@as(f64, 20), layout.getScrollHeight());
    try testing.expectEqual(@as(f64, 0), layout.getCurrentScrollTop());
}

test "view layout: smooth scrolling is immediate in the terminal" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 100, 80, 20);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);

    layout.setScrollPositionSmooth(.{ .scrollTop = 40 });
    try testing.expectEqual(@as(f64, 40), layout.getCurrentScrollTop());
    try testing.expect(!layout.hasPendingScrollAnimation());
}

test "view layout: whitespace transactions update scroll dimensions and viewport data" {
    const allocator = testing.allocator;
    var layout = try ViewLayout.init(allocator, 10, 80, 4);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);
    var id: []const u8 = undefined;
    const Accessor = view_model.IWhitespaceChangeAccessor;
    try testing.expect(try layout.changeWhitespace(&id, struct {
        fn run(out: *[]const u8, accessor: Accessor) anyerror!void {
            out.* = try accessor.insert(2, 0, 5, 0);
        }
    }.run));
    try testing.expectEqual(@as(f64, 15), layout.getScrollHeight());
    try testing.expectEqual(@as(f64, 7), layout.getVerticalOffsetForLineNumber(3, false));
    const zone = (try layout.getWhitespaceAtVerticalOffset(4)).?;
    try testing.expectEqualStrings(id, zone.id);
    try testing.expectEqual(@as(f64, 2), zone.verticalOffset);
    layout.setScrollPositionNow(.{ .scrollTop = 4 });
    const visible = try layout.getWhitespaceViewportData(allocator);
    defer allocator.free(visible);
    try testing.expectEqual(@as(usize, 1), visible.len);
    try testing.expectEqualStrings(id, visible[0].id);
    try testing.expect(try layout.changeWhitespace(id, struct {
        fn run(zone_id: []const u8, accessor: Accessor) anyerror!void {
            try accessor.changeOne(zone_id, 3, 2);
        }
    }.run));
    try testing.expectEqual(@as(f64, 12), layout.getScrollHeight());
    layout.setScrollPositionNow(.{ .scrollTop = 11 });
    try testing.expect(try layout.changeWhitespace(id, struct {
        fn run(zone_id: []const u8, accessor: Accessor) anyerror!void {
            try accessor.remove(zone_id);
        }
    }.run));
    try testing.expectEqual(@as(f64, 10), layout.getScrollHeight());
    try testing.expectEqual(@as(f64, 6), layout.getCurrentScrollTop());
    try testing.expect(!try layout.changeWhitespace({}, struct {
        fn run(_: void, _: Accessor) anyerror!void {}
    }.run));
}

test "view layout: content size event is independent of viewport-clamped scroll dimensions" {
    var layout = try ViewLayout.init(testing.allocator, 4, 80, 20);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);
    const Observer = struct {
        last: ?ContentSizeChangedEvent = null,
        fn onChanged(change: ContentSizeChangedEvent, self: *@This()) !void {
            self.last = change;
        }
    };
    var observer: Observer = .{};
    _ = try layout.onDidContentSizeChange().listen(&observer, Observer.onChanged);
    try testing.expectEqual(@as(f64, 4), layout.getContentHeight());
    try testing.expectEqual(@as(f64, 20), layout.getScrollHeight());
    layout.onLinesInserted(5, 6);
    try testing.expectEqual(@as(f64, 6), layout.getContentHeight());
    try testing.expectEqual(@as(f64, 20), layout.getScrollHeight());
    try testing.expectEqual(ContentSizeChangedEvent.init(0, 4, 0, 6), observer.last.?);
    layout.setMaxLineWidth(12);
    try testing.expectEqual(ContentSizeChangedEvent.init(0, 6, 12, 6), observer.last.?);
    try testing.expectEqual(@as(f64, 12), layout.getContentWidth());
    try testing.expectEqual(@as(f64, 80), layout.getScrollWidth());
}

test "view layout: horizontal scrollbar reserves a row only while content overflows" {
    var layout = try ViewLayout.init(testing.allocator, 5, 10, 5);
    defer layout.deinit();
    layout.configure(false, 0, 0, 0);
    layout.configureHorizontalScrollbar(true);
    try testing.expectEqual(@as(usize, 0), layout.horizontal_scrollbar_height);
    layout.setMaxLineWidth(25);
    try testing.expectEqual(@as(usize, 1), layout.horizontal_scrollbar_height);
    try testing.expectEqual(@as(i32, 4), layout.getCurrentViewport().height);
    layout.setScrollPositionNow(.{ .scrollTop = 100, .scrollLeft = 100 });
    try testing.expectEqual(@as(f64, 1), layout.getCurrentScrollTop());
    try testing.expectEqual(@as(f64, 15), layout.getCurrentScrollLeft());
    layout.setViewport(30, 5);
    try testing.expectEqual(@as(usize, 0), layout.horizontal_scrollbar_height);
    try testing.expectEqual(@as(i32, 5), layout.getCurrentViewport().height);
    try testing.expectEqual(@as(f64, 0), layout.getCurrentScrollTop());
    try testing.expectEqual(@as(f64, 0), layout.getCurrentScrollLeft());
    layout.setViewport(10, 1);
    try testing.expectEqual(@as(usize, 0), layout.horizontal_scrollbar_height);
    layout.setViewport(10, 5);
    layout.configureHorizontalScrollbar(false);
    try testing.expectEqual(@as(usize, 0), layout.horizontal_scrollbar_height);
}
