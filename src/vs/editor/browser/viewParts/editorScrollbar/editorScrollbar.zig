// Port of `src/vs/editor/browser/viewParts/editorScrollbar/editorScrollbar.ts`.
//
// Terminal adaptation: the browser scrollbar is a `SmoothScrollableElement`
// with DOM range/slider parts and bitmap/theme shadows. The terminal paints
// the same scroll state into the reserved right-hand cells: overview-ruler
// markers first, then the half-cell-precision thumb glyph. Ruler markers
// project to half-cells too, so a marker edge can sit on the upper or lower
// half of a row and is drawn with a quadrant or half-block glyph. The thumb
// uses the exact (fractional) slider position and size from `ScrollbarState`,
// and both edges are quantized to half cells. The thumb's mouse hit box covers
// every row the painted thumb touches, so its painted edges remain draggable.
// A terminal row shares one foreground color, so the thumb still owns every
// cell it touches. The horizontal scrollbar paints its track and proportional
// thumb with the lower half block glyph in the reserved bottom row, so the bar
// reads half-height instead of filling the cell. The wheel path ports
// `ScrollableElement._onMouseWheel`:
// scale both axes by `mouseWheelScrollSensitivity`, honor predominant-axis
// scrolling and apply `fastScrollSensitivity` for Alt. Accumulate fractional
// cell remainders and write both offsets through the editor's `ViewLayout`.
// The scroll-state contract comes from the ported
// `scrollbarState` and `decorationsOverviewRuler`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const events = @import("../../../common/viewEvents.zig");
const ViewContext = @import("../../../common/viewModel/viewContext.zig").ViewContext;
const ViewPart = @import("../../view/viewPart.zig").ViewPart;
const rendering = @import("../../view/renderingContext.zig");
const ui = @import("ui");

const editorBrowser = @import("../../editorBrowser.zig");
const RetainedViewPartHost = editorBrowser.RetainedViewPartHost;
const ViewLayout = @import("../../../common/viewLayout/viewLayout.zig").ViewLayout;
const decorationsOverviewRuler = @import("../overviewRuler/decorationsOverviewRuler.zig");
const HorizontalScrollbar = @import("../../../../base/browser/ui/scrollbar/horizontalScrollbar.zig").HorizontalScrollbar;
const scrollbar_state = @import("../../../../base/browser/ui/scrollbar/scrollbarState.zig");

/// Host-resolved scrollbar colors. The terminal does not track hover per cell;
/// the active drag state uses the upstream active thumb color.
pub const Theme = struct {
    track: ui.Color = .{ .r = 30, .g = 30, .b = 30 },
    thumb: ui.Color = .{ .r = 108, .g = 108, .b = 108 },
    thumb_hover: ui.Color = .{ .r = 160, .g = 160, .b = 160 },
    thumb_active: ui.Color = .{ .r = 200, .g = 200, .b = 200 },
};

pub const TerminalScrollbar = struct {
    base: ViewPart = undefined,
    attached: bool = false,
    target: ?RenderTarget = null,
    render_error: ?anyerror = null,
    allocator: Allocator,
    width: usize,
    drag: ?DragState = null,
    hovered: bool = false,
    /// Sub-line remainder of the wheel deltas. The terminal scrolls whole view
    /// lines, so a fractional `mouseWheelScrollSensitivity` accumulates here
    /// instead of being dropped, like upstream's smooth-scroll accumulator.
    wheel_remainder_lines: f64 = 0,
    wheel_remainder_columns: f64 = 0,
    /// Terminal retention: the ruler column and one cell per screen row are
    /// kept across frames; a repaint only rewrites the cells whose thumb or
    /// marker paint changed.
    overview: decorationsOverviewRuler.DecorationsOverviewRuler = .{},
    theme: Theme = .{},
    horizontal: HorizontalScrollbar = .{},
    horizontal_track: ?*ui.Node = null,
    horizontal_thumb: ?*ui.Node = null,
    column: ?*ui.Node = null,
    cells: std.array_list.Managed(Cell),
    column_left: usize = 0,
    column_width: usize = 0,
    column_height: usize = 0,

    const DragState = struct {
        start_row: usize,
        initial_state: scrollbar_state.ScrollbarState,
    };

    const Cell = struct {
        node: *ui.Node,
        color: ui.Color = .{ .r = 0, .g = 0, .b = 0 },
    };

    /// Borrowed only during the synchronous View flush. ViewLines can
    /// change the horizontal bar reservation before our render callback.
    pub const RenderTarget = struct {
        doc: *ui.Document,
        root: *ui.Node,
        layout: *ViewLayout,
        area_height: usize,
        cols: usize,
        gutter: usize,
        width: usize,
        host: ?*RetainedViewPartHost,
    };

    pub fn attach(self: *TerminalScrollbar, context: *ViewContext) void {
        self.base.init(context, .{
            .onConfigurationChanged = onConfiguration,
            .onScrollChanged = onScroll,
            .onThemeChanged = onTheme,
        }, prepareRender, renderPart);
        self.base.should_render_children = shouldRenderRuler;
        self.attached = true;
    }

    // Ruler markers and thumb share cells. Collect both parts before
    // rendering the ruler clears its request.
    fn shouldRenderRuler(part: *const ViewPart) bool {
        const self: *const TerminalScrollbar = @fieldParentPtr("base", part);
        return self.overview.attached and self.overview.base.shouldRender();
    }

    fn onConfiguration(_: *anyopaque, _: *const events.ViewConfigurationChangedEvent) bool {
        return true;
    }
    fn onScroll(_: *anyopaque, _: *const events.ViewScrollChangedEvent) bool {
        return true;
    }
    fn onTheme(_: *anyopaque, _: *const events.ViewThemeChangedEvent) bool {
        return true;
    }

    fn prepareRender(_: *ViewPart, _: *rendering.RenderingContext) void {}

    fn renderPart(part: *ViewPart, _: *rendering.RestrictedRenderingContext) void {
        const self: *TerminalScrollbar = @fieldParentPtr("base", part);
        const target = self.target orelse return;
        self.renderNow(target) catch |err| {
            self.render_error = err;
        };
    }

    fn renderNow(self: *TerminalScrollbar, target: RenderTarget) !void {
        const height = @max(1, target.area_height -| target.layout.horizontal_scrollbar_height);
        try self.render(target.doc, target.root, target.layout, height, target.cols, target.width, target.host);
        try self.renderHorizontal(target.doc, target.root, target.layout, target.gutter, target.host);
    }

    pub fn forceShouldRender(self: *TerminalScrollbar) void {
        if (self.attached) self.base.handler.forceShouldRender();
    }

    pub fn init(allocator: Allocator) TerminalScrollbar {
        return .{
            .allocator = allocator,
            .width = 0,
            .cells = std.array_list.Managed(Cell).init(allocator),
        };
    }

    pub fn deinit(self: *TerminalScrollbar) void {
        if (self.attached) self.base.deinit();
        self.drag = null;
        self.overview.deinit(self.allocator);
        self.cells.deinit();
    }

    /// Drops the retained node pointers when the document that owns them is
    /// being cleared or replaced. The nodes are not touched.
    pub fn resetNodes(self: *TerminalScrollbar) void {
        self.forceShouldRender();
        self.horizontal_track = null;
        self.horizontal_thumb = null;
        self.cells.clearRetainingCapacity();
        self.column = null;
        self.column_left = 0;
        self.column_width = 0;
        self.column_height = 0;
    }

    fn thumbColor(self: *const TerminalScrollbar) ui.Color {
        if (self.drag != null) return self.theme.thumb_active;
        return if (self.hovered) self.theme.thumb_hover else self.theme.thumb;
    }

    /// Tracks pointer hover over the scrollbar column; returns whether the
    /// painted thumb color changed.
    pub fn setHovered(self: *TerminalScrollbar, hovered: bool) bool {
        if (self.hovered == hovered) return false;
        self.hovered = hovered;
        self.forceShouldRender();
        return true;
    }

    pub fn isDragging(self: *const TerminalScrollbar) bool {
        return self.drag != null or self.horizontal.drag != null;
    }

    pub fn setTheme(self: *TerminalScrollbar, theme: Theme) void {
        self.theme = theme;
        self.forceShouldRender();
    }

    pub fn endDrag(self: *TerminalScrollbar) void {
        self.forceShouldRender();
        self.drag = null;
        self.horizontal.drag = null;
    }

    pub fn setHorizontalHovered(self: *TerminalScrollbar, hovered: bool) bool {
        if (self.horizontal.hovered == hovered) return false;
        self.horizontal.hovered = hovered;
        self.forceShouldRender();
        return true;
    }

    pub fn horizontalState(layout: *const ViewLayout) scrollbar_state.ScrollbarState {
        const width: usize = @intCast(layout.getCurrentViewport().width);
        return HorizontalScrollbar.state(width, @intFromFloat(layout.getScrollWidth()), @intFromFloat(layout.getCurrentScrollLeft()));
    }

    pub fn beginHorizontalDrag(self: *TerminalScrollbar, layout: *ViewLayout, column: usize, scroll_by_page: bool) void {
        self.endDrag();
        if (self.horizontal.beginDrag(horizontalState(layout), column, scroll_by_page)) |desired| {
            applyHorizontalScrollPosition(layout, desired);
        }
    }

    pub fn dragHorizontalTo(self: *TerminalScrollbar, layout: *ViewLayout, column: usize) void {
        if (self.horizontal.dragTo(column)) |desired| applyHorizontalScrollPosition(layout, desired);
    }

    fn applyHorizontalScrollPosition(layout: *ViewLayout, desired: f64) void {
        const max = layout.getScrollWidth() - layout.viewport_width;
        const clamped = @min(max, @max(0, desired));
        layout.setScrollPositionNow(.{ .scrollLeft = @round(clamped) });
    }

    /// The horizontal track is a sibling of the overview ruler, anchored
    /// below the text viewport and excluding the gutter and ruler columns.
    pub fn renderHorizontal(
        self: *TerminalScrollbar,
        doc: *ui.Document,
        root: *ui.Node,
        layout: *ViewLayout,
        gutter: usize,
        host: ?*RetainedViewPartHost,
    ) !void {
        const state_x = horizontalState(layout);
        if (layout.horizontal_scrollbar_height == 0 or !state_x.isNeeded()) {
            if (self.horizontal_track) |track| {
                if (host) |retained| retained.removeSubtree(track);
                track.remove();
                self.horizontal_track = null;
                self.horizontal_thumb = null;
                self.horizontal.drag = null;
            }
            return;
        }
        // The horizontal strip spans one cell row. A full-cell background
        // reads as a bar twice as thick as upstream's thin scrollbar, so the
        // track and thumb paint the lower half block glyph (U+2584) in their
        // colors instead of filling the cell.
        const track_cells: usize = @intFromFloat(@ceil(state_x.getRectangleLargeSize()));
        const thumb_cells: usize = @intFromFloat(@ceil(state_x.getSliderSize()));
        const thumb_color = if (self.horizontal.drag != null) self.theme.thumb_active else if (self.horizontal.hovered) self.theme.thumb_hover else self.theme.thumb;
        const track_style: ui.Style = .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(gutter) },
            .top = .{ .cells = @floatFromInt(layout.getCurrentViewport().height) },
            .width = .{ .cells = @floatCast(state_x.getRectangleLargeSize()) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .white_space = .pre,
            .color = self.theme.track,
        };
        const thumb_style: ui.Style = .{
            .position = .absolute,
            .left = .{ .cells = @floatCast(state_x.getSliderPosition()) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatCast(state_x.getSliderSize()) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .white_space = .pre,
            .color = thumb_color,
        };
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        if (self.horizontal_track == null) {
            const track = try doc.createElement(.div);
            try track.setStyle(track_style);
            _ = try track.appendChild(try doc.createText(try halfBlockRun(scratch.allocator(), track_cells)));
            const thumb = try doc.createElement(.div);
            try thumb.setStyle(thumb_style);
            _ = try thumb.appendChild(try doc.createText(try halfBlockRun(scratch.allocator(), thumb_cells)));
            _ = try track.appendChild(thumb);
            _ = try root.appendChild(track);
            self.horizontal_track = track;
            self.horizontal_thumb = thumb;
            if (host) |retained| try retained.addSubtree(track);
        } else {
            const track = self.horizontal_track.?;
            const thumb = self.horizontal_thumb.?;
            if (!std.meta.eql(track.style(), track_style) or !std.meta.eql(thumb.style(), thumb_style)) {
                try track.setStyle(track_style);
                try thumb.setStyle(thumb_style);
                try updateHalfBlockRun(track.firstChild(), scratch.allocator(), track_cells);
                try updateHalfBlockRun(thumb.firstChild(), scratch.allocator(), thumb_cells);
                if (host) |retained| try retained.rebuildSubtree(track);
            }
        }
    }

    /// Port of the scrollbar slider's pointer-down behavior. Starts a drag,
    /// jumping to the clicked track position when the press is not on the
    /// thumb.
    pub fn beginDrag(
        self: *TerminalScrollbar,
        layout: *ViewLayout,
        x: usize,
        y: usize,
        cols: usize,
        scrollbar_width: usize,
        height: usize,
    ) void {
        if (height == 0) return;
        var scroll_state = verticalState(layout);
        if (!scroll_state.isNeeded()) return;

        const halves = thumbHalfGeometry(scroll_state, height);
        const row = @min(y, height - 1);
        const in_thumb = cols -| scrollbar_width <= x and halves.partAt(row) != null;
        if (!in_thumb) {
            const desired = scroll_state.getDesiredScrollPositionFromOffset(@floatFromInt(row));
            const applied = applyScrollPosition(layout, desired);
            _ = scroll_state.setScrollPosition(@floatFromInt(applied));
        }
        self.drag = .{ .start_row = row, .initial_state = scroll_state };
        self.forceShouldRender();
    }

    /// Port of ScrollableElement._onMouseWheel: normalize both axes,
    /// optionally keep the predominant axis, apply fast scrolling, and
    /// update the shared scrollable atomically. The terminal decoder already
    /// maps Shift+wheel to horizontal notches and reports cell distances.
    pub fn delegateScrollFromMouseWheelEvent(
        self: *TerminalScrollbar,
        layout: *ViewLayout,
        delta_x: i32,
        delta_y: i32,
        mods: ui.Modifiers,
        mouse_wheel_scroll_sensitivity: f64,
        fast_scroll_sensitivity: f64,
        scroll_predominant_axis: bool,
    ) bool {
        var x = @as(f64, @floatFromInt(delta_x)) * mouse_wheel_scroll_sensitivity;
        var y = @as(f64, @floatFromInt(delta_y)) * mouse_wheel_scroll_sensitivity;
        if (scroll_predominant_axis) {
            if (@abs(y) >= @abs(x)) x = 0 else y = 0;
        }
        if (mods.alt) {
            x *= fast_scroll_sensitivity;
            y *= fast_scroll_sensitivity;
        }
        const dx = wholeWheelDelta(&self.wheel_remainder_columns, x);
        const dy = wholeWheelDelta(&self.wheel_remainder_lines, y);
        if (dx == 0 and dy == 0) return false;

        const old_left = layout.getCurrentScrollLeft();
        const old_top = layout.getCurrentScrollTop();
        const desired = layout.validateScrollPosition(.{
            .scrollLeft = old_left + dx,
            .scrollTop = old_top + dy,
        });
        if (desired.scrollLeft == old_left and desired.scrollTop == old_top) return false;
        layout.setScrollPositionNow(.{ .scrollLeft = desired.scrollLeft, .scrollTop = desired.scrollTop });
        return true;
    }

    fn wholeWheelDelta(remainder: *f64, delta: f64) f64 {
        if (delta == 0) return 0;
        remainder.* += delta;
        const whole = @trunc(remainder.*);
        remainder.* -= whole;
        return std.math.clamp(whole, -1_000_000, 1_000_000);
    }

    pub fn dragTo(self: *TerminalScrollbar, layout: *ViewLayout, y: usize, height: usize) bool {
        const drag = self.drag orelse return false;
        if (height == 0) return false;
        const row = @min(y, height - 1);
        const delta = @as(f64, @floatFromInt(row)) - @as(f64, @floatFromInt(drag.start_row));
        const desired = drag.initial_state.getDesiredScrollPositionFromDelta(delta);
        _ = applyScrollPosition(layout, desired);
        return true;
    }

    /// The diff overview shares the modified editor's vertical viewport,
    /// including any row reserved for a horizontal scrollbar.
    pub fn verticalState(layout: *const ViewLayout) scrollbar_state.ScrollbarState {
        return scrollbar_state.ScrollbarState.initWithMinimumSliderSize(
            0,
            1,
            0,
            @floatFromInt(layout.getCurrentViewport().height),
            layout.getScrollHeight(),
            layout.getCurrentScrollTop(),
            1,
        );
    }

    /// Paints the overview ruler and thumb into the reserved column.
    pub fn render(
        self: *TerminalScrollbar,
        doc: *ui.Document,
        root: *ui.Node,
        layout: *ViewLayout,
        text_height: usize,
        cols: usize,
        column_width: usize,
        host: ?*RetainedViewPartHost,
    ) !void {
        if (column_width < 1) {
            if (self.column != null) self.removeColumn(host);
            return;
        }
        const left = cols -| column_width;
        if (left >= cols) return;

        const row_markers = self.overview.rows;
        const halves = thumbHalfGeometry(verticalState(layout), text_height);

        const previous_cells = self.cells.items.len;
        var new_column = false;
        if (self.column == null) {
            const column = try doc.createElement(.div);
            try column.setStyle(columnStyle(left, column_width, text_height));
            _ = try root.appendChild(column);
            self.column = column;
            self.column_left = left;
            self.column_width = column_width;
            self.column_height = text_height;
            new_column = true;
        }
        const column = self.column.?;
        var geometry_changed = false;
        if (!new_column) {
            if (self.column_left != left or self.column_width != column_width) {
                try column.setStyle(columnStyle(left, column_width, text_height));
                self.column_left = left;
                self.column_width = column_width;
                self.column_height = text_height;
                geometry_changed = true;
            } else if (self.column_height != text_height) {
                try column.setStyleField(.height, .{ .cells = @floatFromInt(text_height) });
                self.column_height = text_height;
                geometry_changed = true;
            }
        }

        while (self.cells.items.len < text_height) {
            const cell_row = self.cells.items.len;
            const cell = try doc.createElement(.div);
            try cell.setStyle(cellStyle(cell_row, column_width));
            const glyph = try doc.createTextBorrowed("");
            _ = try cell.appendChild(glyph);
            _ = try column.appendChild(cell);
            try self.cells.append(.{ .node = cell });
        }
        while (self.cells.items.len > text_height) {
            const dropped = self.cells.pop().?;
            if (host) |retained| retained.removeSubtree(dropped.node);
            dropped.node.remove();
        }
        if (geometry_changed) {
            for (self.cells.items) |cell| {
                try cell.node.setStyleField(.width, .{ .cells = @floatFromInt(column_width) });
            }
        }

        if (new_column) {
            var row: usize = 0;
            while (row < text_height) : (row += 1) {
                const paint = desiredCell(row_markers, halves, row, self.thumbColor());
                _ = paintCell(&self.cells.items[row], paint.glyph, paint.color);
            }
            if (host) |retained| try retained.addSubtree(column);
            return;
        }

        if (geometry_changed) {
            var row: usize = 0;
            while (row < text_height) : (row += 1) {
                const paint = desiredCell(row_markers, halves, row, self.thumbColor());
                _ = paintCell(&self.cells.items[row], paint.glyph, paint.color);
            }
            if (host) |retained| try retained.rebuildSubtree(column);
            return;
        }

        var row: usize = 0;
        while (row < text_height) : (row += 1) {
            const paint = desiredCell(row_markers, halves, row, self.thumbColor());
            const changed = paintCell(&self.cells.items[row], paint.glyph, paint.color);
            if (row >= previous_cells) {
                if (host) |retained| try retained.addSubtree(self.cells.items[row].node);
            } else if (changed) {
                if (host) |retained| try retained.rebuildSubtree(self.cells.items[row].node);
            }
        }
    }

    fn removeColumn(self: *TerminalScrollbar, host: ?*RetainedViewPartHost) void {
        if (self.column) |column| {
            if (host) |retained| retained.removeSubtree(column);
            column.remove();
        } else {
            for (self.cells.items) |cell| {
                if (host) |retained| retained.removeSubtree(cell.node);
                cell.node.remove();
            }
        }
        self.cells.clearRetainingCapacity();
        self.column = null;
        self.column_left = 0;
        self.column_width = 0;
        self.column_height = 0;
    }
};

const half_block = "\u{2584}";

/// Repeats the lower half block across `cells` so a one-row scrollbar strip
/// paints half-height instead of filling the cell.
fn halfBlockRun(allocator: Allocator, cells: usize) ![]u8 {
    const run = try allocator.alloc(u8, cells * half_block.len);
    for (0..cells) |index| @memcpy(run[index * half_block.len ..][0..half_block.len], half_block);
    return run;
}

/// Replaces a half-block run only when its cell count changed; a moving thumb
/// keeps the track length and only repaints its color.
fn updateHalfBlockRun(node: ?*ui.Node, allocator: Allocator, cells: usize) !void {
    const text = node orelse return;
    if (text.kind() != .text) return;
    if (text.textData().len == cells * half_block.len) return;
    try text.setTextContent(try halfBlockRun(allocator, cells));
}

const CellPaint = struct {
    glyph: []const u8,
    color: ui.Color,
};

fn columnStyle(left: usize, width: usize, height: usize) ui.Style {
    return .{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(left) },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .overflow = .hidden,
    };
}

fn cellStyle(row: usize, width: usize) ui.Style {
    return .{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(row) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .white_space = .pre,
    };
}

fn desiredCell(
    row_markers: []const ?decorationsOverviewRuler.Marker,
    halves: ThumbHalves,
    row: usize,
    thumb_color: ui.Color,
) CellPaint {
    if (halves.partAt(row)) |vertical| {
        return .{ .glyph = markerGlyph(.full, vertical), .color = thumb_color };
    }
    const marker = if (row < row_markers.len) row_markers[row] else null;
    if (marker) |paint| {
        return .{ .glyph = markerGlyph(paint.lane, paint.vertical), .color = color(paint.color) };
    }
    return .{ .glyph = "", .color = .{ .r = 0, .g = 0, .b = 0 } };
}

/// Rewrites one retained scrollbar cell. Returns whether its painted glyph or
/// colour changed.
fn paintCell(cell: *TerminalScrollbar.Cell, glyph: []const u8, cell_color: ui.Color) bool {
    const text = cell.node.firstChild() orelse return false;
    if (cell.color.eql(cell_color) and std.mem.eql(u8, text.textData(), glyph)) return false;
    cell.color = cell_color;
    // desiredCell selects string literals, so the text survives cell-list growth.
    text.setTextBorrowed(glyph);
    text.setStyle(.{ .color = cell_color }) catch return false;
    cell.node.setStyleField(.color, cell_color) catch return false;
    return true;
}

fn markerGlyph(lane: decorationsOverviewRuler.Lane, vertical: decorationsOverviewRuler.Vertical) []const u8 {
    return switch (vertical) {
        .full => switch (lane) {
            .left => "▐ ",
            .center => " ▌",
            .right => " ▐",
            .full => "▐█",
        },
        .upper => switch (lane) {
            .left => "▝ ",
            .center => " ▘",
            .right => " ▝",
            .full => "▝▀",
        },
        .lower => switch (lane) {
            .left => "▗ ",
            .center => " ▖",
            .right => " ▗",
            .full => "▗▄",
        },
    };
}

const ThumbHalves = struct {
    top: usize,
    end: usize,

    /// Pointer events address whole rows. Either painted half is draggable.
    pub fn partAt(self: ThumbHalves, row: usize) ?decorationsOverviewRuler.Vertical {
        const row_start = row * 2;
        const row_end = row_start + 2;
        if (self.end <= row_start or self.top >= row_end) return null;
        if (self.top <= row_start and self.end >= row_end) return .full;
        if (self.top <= row_start) return .upper;
        return .lower;
    }
};

pub fn thumbHalfGeometry(state: scrollbar_state.ScrollbarState, track_height: usize) ThumbHalves {
    if (!state.isNeeded() or track_height == 0) return .{ .top = 0, .end = 0 };
    const total_halves = track_height * 2;

    // Round each edge independently from the exact geometry, so the thumb size
    // keeps its fractional half-cell instead of being forced to whole cells.
    const exact_top = state.getSliderPositionExact();
    const raw_top = @round(exact_top * 2);
    const raw_end = @round((exact_top + state.getSliderSizeExact()) * 2);

    const top: usize = if (raw_top <= 0)
        0
    else if (raw_top >= @as(f64, @floatFromInt(total_halves - 1)))
        total_halves - 1
    else
        @intFromFloat(raw_top);
    var end: usize = if (raw_end <= 0)
        0
    else if (raw_end >= @as(f64, @floatFromInt(total_halves)))
        total_halves
    else
        @intFromFloat(raw_end);
    if (end <= top) end = @min(top + 1, total_halves);
    return .{ .top = top, .end = end };
}

fn applyScrollPosition(layout: *ViewLayout, desired: f64) usize {
    const max_scroll: usize = @intFromFloat(@max(0, layout.getScrollHeight() - @as(f64, @floatFromInt(layout.getCurrentViewport().height))));
    const clamped: usize = if (!(desired > 0))
        0
    else if (desired >= @as(f64, @floatFromInt(max_scroll)))
        max_scroll
    else
        @min(@as(usize, @intFromFloat(@round(desired))), max_scroll);
    layout.setScrollPositionNow(.{ .scrollTop = @floatFromInt(clamped) });
    return clamped;
}

fn color(rgb: [3]u8) ui.Color {
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
}

test "editorScrollbar: half-cell marker glyphs cover every lane" {
    const testing = std.testing;

    try testing.expectEqualStrings("▐ ", markerGlyph(.left, .full));
    try testing.expectEqualStrings("▝ ", markerGlyph(.left, .upper));
    try testing.expectEqualStrings("▗ ", markerGlyph(.left, .lower));
    try testing.expectEqualStrings(" ▌", markerGlyph(.center, .full));
    try testing.expectEqualStrings(" ▘", markerGlyph(.center, .upper));
    try testing.expectEqualStrings(" ▖", markerGlyph(.center, .lower));
    try testing.expectEqualStrings(" ▐", markerGlyph(.right, .full));
    try testing.expectEqualStrings(" ▝", markerGlyph(.right, .upper));
    try testing.expectEqualStrings(" ▗", markerGlyph(.right, .lower));
    try testing.expectEqualStrings("▐█", markerGlyph(.full, .full));
    try testing.expectEqualStrings("▝▀", markerGlyph(.full, .upper));
    try testing.expectEqualStrings("▗▄", markerGlyph(.full, .lower));
}

test "editorScrollbar: thumb edges use the exact fractional size" {
    const testing = std.testing;
    // Five visible lines over 13 give a 25/13-cell slider; both edges land on
    // half cells instead of rounding the size down to one whole cell.
    const state = scrollbar_state.ScrollbarState.initWithMinimumSliderSize(0, 1, 0, 5, 13, 1, 1);
    const halves = thumbHalfGeometry(state, 5);

    try testing.expectEqual(@as(usize, 1), halves.top);
    try testing.expectEqual(@as(usize, 5), halves.end);
}

pub fn EditorTests(comptime editor_factory: type) type {
    return struct {
        test "editorScrollbar: wheel sensitivity, fast scroll and remainder" {
            const testing = std.testing;
            const allocator = testing.allocator;
            const io = std.testing.io;

            var text: std.Io.Writer.Allocating = .init(allocator);
            defer text.deinit();
            for (0..50) |i| try text.writer.print("line {d}\n", .{i});

            const editor = try editor_factory.createFromText(allocator, io, text.written(), "test.txt", 40, 12);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var scrollbar = TerminalScrollbar.init(allocator);
            defer scrollbar.deinit();

            // A quarter sensitivity leaves a sub-line remainder.
            try testing.expect(!scrollbar.delegateScrollFromMouseWheelEvent(editor.viewLayout(), 0, 3, .{}, 0.25, 1.0, true));
            try testing.expectEqual(@as(usize, 1), editor.topViewLine());
            try testing.expect(scrollbar.delegateScrollFromMouseWheelEvent(editor.viewLayout(), 0, 3, .{}, 0.25, 1.0, true));
            try testing.expectEqual(@as(usize, 2), editor.topViewLine());

            // Default sensitivity moves one input line per reported line.
            try testing.expect(scrollbar.delegateScrollFromMouseWheelEvent(editor.viewLayout(), 0, 3, .{}, 1.0, 1.0, true));
            try testing.expectEqual(@as(usize, 5), editor.topViewLine());

            // Alt applies fastScrollSensitivity.
            try testing.expect(scrollbar.delegateScrollFromMouseWheelEvent(
                editor.viewLayout(),
                0,
                2,
                .{ .alt = true },
                1.0,
                5.0,
                true,
            ));
            try testing.expectEqual(@as(usize, 15), editor.topViewLine());

            // Clamps at the end of the scroll-beyond range: the last line can reach
            // the top of the viewport.
            _ = scrollbar.delegateScrollFromMouseWheelEvent(editor.viewLayout(), 0, 1000, .{}, 1.0, 1.0, true);
            try testing.expectEqual(editor.viewLineCount(), editor.topViewLine());
        }

        test "editorScrollbar: track press jumps and thumb drag scrolls" {
            const testing = std.testing;
            const allocator = testing.allocator;
            const io = std.testing.io;

            var text: std.Io.Writer.Allocating = .init(allocator);
            defer text.deinit();
            for (0..50) |i| try text.writer.print("line {d}\n", .{i});

            const editor = try editor_factory.createFromText(allocator, io, text.written(), "test.txt", 40, 12);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var scrollbar = TerminalScrollbar.init(allocator);
            defer scrollbar.deinit();
            const height = editor.textHeight();
            const cols = editor.screen_width;
            const state = TerminalScrollbar.verticalState(editor.viewLayout());
            try testing.expect(state.isNeeded());
            const first_row = thumbHalfGeometry(state, height).top / 2;

            // A press below the thumb jumps toward the end of the document.
            scrollbar.beginDrag(editor.viewLayout(), cols - 1, height - 1, cols, 1, height);
            try testing.expect(scrollbar.isDragging());
            const track_top = editor.topViewLine();
            try testing.expect(track_top > 1);
            if (height > 1) try testing.expect(scrollbar.dragTo(editor.viewLayout(), height - 2, height));
            scrollbar.endDrag();
            try testing.expect(!scrollbar.isDragging());

            try testing.expect(scrollbar.setHovered(true));
            try testing.expect(!scrollbar.setHovered(true));
            try testing.expect(scrollbar.setHovered(false));

            // Grabbing the thumb and dragging two rows down advances the viewport.
            scrollbar.beginDrag(editor.viewLayout(), cols - 1, first_row, cols, 1, height);
            try testing.expect(scrollbar.isDragging());
            const before = editor.topViewLine();
            const target = @min(height - 1, first_row + 2);
            _ = scrollbar.dragTo(editor.viewLayout(), target, height);
            scrollbar.endDrag();
            try testing.expect(editor.topViewLine() >= before);
        }

        test "editorScrollbar: unchanged thumb rows keep their glyphs when the viewport grows" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const lines: [40]u8 = @splat('\n');
            const editor = try editor_factory.createFromText(allocator, io, &lines, "test.txt", 40, 12);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var doc = try ui.Document.init(allocator, .{ .cols = 40, .rows = 32 });
            defer doc.deinit();
            const root = try doc.createElement(.div);
            doc.setRoot(root);
            var scrollbar = TerminalScrollbar.init(allocator);
            defer scrollbar.deinit();

            for ([_]usize{ 12, 32 }) |height| {
                editor.setViewport(40, height);
                try scrollbar.render(&doc, root, editor.viewLayout(), editor.textHeight(), 40, 2, null);
                for (scrollbar.cells.items[0..2]) |cell| {
                    try std.testing.expectEqualStrings("▐█", cell.node.firstChild().?.textData());
                }
            }
        }
    };
}
