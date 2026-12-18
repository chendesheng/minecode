//! A manual two-axis scroll view: a clipped viewport, a translated content
//! box and optional proportional scrollbars.
//!
//! The terminal layout has no CSS `overflow: scroll`/`auto`: `overflow` is
//! only visible/hidden/clip, so views that can overflow use this helper. The
//! caller appends content to `contentNode()` in whole cells, sets the content
//! extents, and calls `init` again after a document rebuild. The scrollbar
//! width is owned by `ScrollView`'s scrollbar API: `fitWidth` reserves it for an
//! auto-sized box, `contentWidth`/`optimalWidth`/`paintBar` serve cell-grid
//! lists, and callers never add or subtract the bar themselves.
//!
//! A `ScrollView` owns no heap memory. The wheel listener stores `self` as its
//! context, so the `ScrollView` storage must outlive the nodes it creates.
//!
//! ```zig
//! var view: ui.ScrollView = undefined;
//! try view.init(doc, panel, .{
//!     .width = 40,
//!     .height = 10,
//!     .content_width = 80,
//!     .content_height = 30,
//! });
//! const rows = view.contentNode();
//! ```
//!
//! Vertical-only callers keep the original behavior: when `content_width` is
//! omitted (zero), it defaults to the viewport width and the horizontal axis
//! never overflows.

const std = @import("std");
const dom = @import("../dom/dom.zig");
const cell_mod = @import("../render/cell.zig");
const scroll = @import("scroll.zig");
const style = @import("../style/style.zig");

const Color = style.Color;
const Document = dom.Document;
const Node = dom.Node;
const ScrollWindow = scroll.ScrollWindow;

pub const default_track_color = Color{ .r = 34, .g = 36, .b = 46 };
pub const default_thumb_color = Color{ .r = 96, .g = 102, .b = 128 };

/// The UI-owned width of a terminal scrollbar. Views ask `ScrollView` for
/// content/optimal widths and painting; they never compute this themselves.
const bar_width: usize = 1;

fn hasScrollbar(rows: usize, content_rows: usize) bool {
    return rows > 0 and content_rows > rows;
}

pub const ScrollCallback = struct {
    context: ?*anyopaque = null,
    callback: *const fn (context: ?*anyopaque, left: usize, top: usize) void,
};

pub const Options = struct {
    left: f64 = 0,
    top: f64 = 0,
    width: usize,
    height: usize,
    /// Full horizontal content extent. Zero means "same as the viewport".
    content_width: usize = 0,
    content_height: usize,
    initial_scroll_left: usize = 0,
    initial_scroll: usize = 0,
    scrollbar: bool = true,
    scrollbar_width: usize = bar_width,
    round_thumb: bool = false,
    horizontal_scrollbar: bool = false,
    horizontal_scrollbar_height: usize = bar_width,
    /// A view whose owner handles wheel input can use just the retained
    /// clipped viewport and translation without a second wheel listener.
    handle_mouse_wheel: bool = true,
    /// Whether `ScrollView` owns vertical scrollbar pointer drag and track
    /// presses, like upstream `ScrollableElement`. Owners with their own
    /// pointer stream can disable the built-in listener.
    handle_scrollbar: bool = true,
    /// Upstream `ScrollableElement.options.scrollByPage`: a track press pages
    /// by the viewport height instead of centering the slider.
    scroll_by_page: bool = false,
    background: ?Color = null,
    track_color: ?Color = default_track_color,
    thumb_color: Color = default_thumb_color,
    /// Called after user-driven wheel scrolling; programmatic `scrollTo*`
    /// calls do not fire it, so a host can mirror the position without a loop.
    on_scroll: ?ScrollCallback = null,
};

/// Widths returned by `fitWidth` for an auto-sized scrollable box. `width` is
/// the border box, `body_width` is the area inside the border (including the
/// scrollbar), and `content_width` excludes both the border and the bar.
pub const WidthFit = struct {
    width: usize,
    body_width: usize,
    content_width: usize,
    scrollbar: bool,
};

pub const ScrollView = struct {
    doc: *Document,
    root: *Node,
    viewport: *Node,
    content: *Node,
    track: ?*Node = null,
    thumb: ?*Node = null,
    horizontal_track: ?*Node = null,
    horizontal_thumb: ?*Node = null,
    scrollbar_width: usize = bar_width,
    round_thumb: bool = false,
    horizontal_scrollbar_height: usize = bar_width,

    /// Height of the vertical viewport (excludes a horizontal scrollbar).
    viewport_height: usize = 0,
    /// Width of the horizontal viewport (excludes a vertical scrollbar).
    content_width: usize = 0,
    viewport_width: usize = 0,
    content_height: usize = 0,
    scroll_top: usize = 0,
    scroll_left: usize = 0,
    /// Last outer viewport rectangle, used to reflow children when the
    /// vertical scrollbar is toggled without recreating the scroll view.
    left: f64 = 0,
    top: f64 = 0,
    width: usize = 0,
    height: usize = 0,
    has_scrollbar: bool = false,
    has_horizontal_scrollbar: bool = false,
    thumb_height: usize = 1,
    thumb_width: usize = 1,
    scroll_y: ScrollWindow = .{},
    scroll_x: ScrollWindow = .{},
    on_scroll: ?ScrollCallback = null,
    handle_scrollbar: bool = true,
    scroll_by_page: bool = false,
    scrollbar_drag: ?ScrollbarDrag = null,

    const ScrollbarDrag = struct {
        capture: *Node,
        start_pointer_y: usize,
        start_thumb_top: usize,
    };

    /// Creates the viewport/content/scrollbar nodes under `parent`. The caller
    /// must keep `self` alive while the document exists.
    pub fn init(self: *ScrollView, doc: *Document, parent: *Node, options: Options) !void {
        const requested_width = if (options.content_width == 0)
            options.width
        else
            options.content_width;

        // Two passes let a horizontal scrollbar create enough vertical overflow
        // to need the vertical scrollbar, and vice versa.
        var has_vertical = options.scrollbar and options.content_height > options.height;
        var has_horizontal = options.horizontal_scrollbar and requested_width > options.width;
        var viewport_width: usize = 0;
        var viewport_height: usize = 0;
        for (0..2) |_| {
            viewport_width = options.width -|
                (if (has_vertical) options.scrollbar_width else 0);
            viewport_height = options.height -|
                (if (has_horizontal) options.horizontal_scrollbar_height else 0);
            has_vertical = options.scrollbar and options.content_height > viewport_height;
            has_horizontal = options.horizontal_scrollbar and requested_width > viewport_width;
        }
        viewport_width = @max(1, options.width -|
            (if (has_vertical) options.scrollbar_width else 0));
        viewport_height = @max(1, options.height -|
            (if (has_horizontal) options.horizontal_scrollbar_height else 0));

        const content_width = @max(requested_width, viewport_width);
        var scroll_x = ScrollWindow.init(viewport_width, content_width, options.initial_scroll_left);
        var scroll_y = ScrollWindow.init(viewport_height, options.content_height, options.initial_scroll);
        scroll_x.offset = @min(scroll_x.offset, scroll_x.maxOffset());
        scroll_y.offset = @min(scroll_y.offset, scroll_y.maxOffset());

        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatCast(options.left) },
            .top = .{ .cells = @floatCast(options.top) },
            .width = .{ .cells = @floatFromInt(options.width) },
            .height = .{ .cells = @floatFromInt(options.height) },
            .background = options.background,
        });
        _ = try parent.appendChild(root);

        const viewport = try doc.createElement(.div);
        try viewport.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(viewport_width) },
            .height = .{ .cells = @floatFromInt(viewport_height) },
            .overflow = .clip,
        });
        _ = try root.appendChild(viewport);

        const content = try doc.createElement(.div);
        try content.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(content_width) },
            .height = .{ .cells = @floatFromInt(options.content_height) },
            .translate_y = -@as(f32, @floatFromInt(scroll_y.offset)),
            .translate_x = -@as(f32, @floatFromInt(scroll_x.offset)),
        });
        _ = try viewport.appendChild(content);

        var track: ?*Node = null;
        var thumb: ?*Node = null;
        if (has_vertical) {
            const track_node = try doc.createElement(.div);
            try track_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(viewport_width) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(options.scrollbar_width) },
                .height = .{ .cells = @floatFromInt(viewport_height) },
                .background = options.track_color,
            });
            if (options.handle_scrollbar) try track_node.addEventListener(.{
                .context = self,
                .mouse_down = onScrollbarMouse,
                .mouse_move = onScrollbarMouse,
                .mouse_up = onScrollbarMouse,
                .click = onScrollbarMouse,
                .pointer_cancel = onScrollbarMouse,
            });
            _ = try root.appendChild(track_node);
            track = track_node;

            const thumb_height = verticalThumbHeight(viewport_height, options.content_height, options.round_thumb);
            const thumb_node = try doc.createElement(.div);
            try thumb_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(options.scrollbar_width) },
                .height = .{ .cells = @floatFromInt(thumb_height) },
                .background = options.thumb_color,
            });
            _ = try track_node.appendChild(thumb_node);
            thumb = thumb_node;
        }

        var horizontal_track: ?*Node = null;
        var horizontal_thumb: ?*Node = null;
        if (has_horizontal) {
            const track_node = try doc.createElement(.div);
            try track_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(viewport_height) },
                .width = .{ .cells = @floatFromInt(viewport_width) },
                .height = .{ .cells = @floatFromInt(options.horizontal_scrollbar_height) },
                .background = options.track_color,
            });
            _ = try root.appendChild(track_node);
            horizontal_track = track_node;

            const thumb_width = horizontalThumbWidth(viewport_width, content_width);
            const thumb_node = try doc.createElement(.div);
            try thumb_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(thumb_width) },
                .height = .{ .cells = @floatFromInt(options.horizontal_scrollbar_height) },
                .background = options.thumb_color,
            });
            _ = try track_node.appendChild(thumb_node);
            horizontal_thumb = thumb_node;
        }

        self.* = .{
            .doc = doc,
            .root = root,
            .viewport = viewport,
            .content = content,
            .track = track,
            .thumb = thumb,
            .horizontal_track = horizontal_track,
            .horizontal_thumb = horizontal_thumb,
            .scrollbar_width = options.scrollbar_width,
            .round_thumb = options.round_thumb,
            .horizontal_scrollbar_height = options.horizontal_scrollbar_height,
            .viewport_height = viewport_height,
            .viewport_width = viewport_width,
            .content_width = viewport_width,
            .content_height = options.content_height,
            .scroll_top = scroll_y.offset,
            .scroll_left = scroll_x.offset,
            .left = options.left,
            .top = options.top,
            .width = options.width,
            .height = options.height,
            .has_scrollbar = has_vertical,
            .has_horizontal_scrollbar = has_horizontal,
            .thumb_height = verticalThumbHeight(viewport_height, options.content_height, options.round_thumb),
            .thumb_width = horizontalThumbWidth(viewport_width, content_width),
            .scroll_y = scroll_y,
            .scroll_x = scroll_x,
            .on_scroll = options.on_scroll,
            .handle_scrollbar = options.handle_scrollbar,
            .scroll_by_page = options.scroll_by_page,
        };
        if (options.handle_mouse_wheel) try root.addEventListener(.{ .context = self, .wheel = onWheel });
        self.apply();
    }

    pub fn contentNode(self: *ScrollView) *Node {
        return self.content;
    }

    pub fn rootNode(self: *ScrollView) *Node {
        return self.root;
    }

    pub fn scrollTop(self: *const ScrollView) usize {
        return self.scroll_top;
    }

    pub fn scrollLeft(self: *const ScrollView) usize {
        return self.scroll_left;
    }

    pub fn hasVerticalScrollbar(self: *const ScrollView) bool {
        return self.has_scrollbar;
    }

    /// Width of the horizontal viewport (excludes the vertical scrollbar).
    pub fn viewportWidth(self: *const ScrollView) usize {
        return self.content_width;
    }

    /// Scrollbar colors for cell-grid list painting.
    pub const ScrollbarColors = struct {
        track: Color,
        thumb: Color,
    };

    pub const default_bar_colors = ScrollbarColors{
        .track = .{ .r = 30, .g = 32, .b = 40 },
        .thumb = .{ .r = 105, .g = 108, .b = 122 },
    };

    /// Width available to list content after reserving the vertical bar.
    pub fn contentWidth(total_width: usize, rows: usize, content_rows: usize) usize {
        if (!hasScrollbar(rows, content_rows) or total_width <= bar_width) return total_width;
        return total_width - bar_width;
    }

    /// Optimal width for a view whose widest content is `content_width`.
    pub fn optimalWidth(content_width: usize, rows: usize, content_rows: usize) usize {
        return content_width + if (hasScrollbar(rows, content_rows)) bar_width else 0;
    }

    /// Paints a cell-grid list's track and proportional thumb in the reserved
    /// columns. The UI owns the bar width and its placement.
    pub fn paintBar(
        grid: *cell_mod.CellGrid,
        viewport: style.Rect,
        content_rows: usize,
        scroll_top: f64,
        colors: ScrollbarColors,
    ) void {
        const total_width = viewport.w.snap();
        const rows = viewport.h.snap();
        if (!hasScrollbar(rows, content_rows) or total_width <= bar_width) return;

        const x: f64 = @floatFromInt(viewport.x.snap() + total_width - bar_width);
        const y: f64 = @floatFromInt(viewport.y.snap());
        const height: f64 = @floatFromInt(rows);
        const total: f64 = @floatFromInt(content_rows);
        const thumb_height = @max(@as(f64, 1), @round(height * height / total));
        const offset = std.math.clamp(scroll_top, 0, total - height);
        const thumb_top = @round((height - thumb_height) * offset / (total - height));

        grid.fillRect(x, y, @floatFromInt(bar_width), height, .{ .bg = cell_mod.packColor(colors.track) });
        grid.fillRect(x, y + thumb_top, @floatFromInt(bar_width), thumb_height, .{ .bg = cell_mod.packColor(colors.thumb) });
    }

    /// Full horizontal content extent.
    pub fn contentExtentWidth(self: *const ScrollView) usize {
        return self.scroll_x.content;
    }

    pub fn maxScroll(self: *const ScrollView) usize {
        return self.scroll_y.maxOffset();
    }

    pub fn maxScrollX(self: *const ScrollView) usize {
        return self.scroll_x.maxOffset();
    }

    /// Scrolls by `delta` whole cells (positive scrolls down). Programmatic:
    /// does not fire `on_scroll`.
    pub fn scrollBy(self: *ScrollView, delta: i32) bool {
        if (!self.scroll_y.scrollBy(delta)) return false;
        self.scroll_top = self.scroll_y.offset;
        self.apply();
        return true;
    }

    /// Scrolls by `delta` whole cells (positive scrolls right). Programmatic:
    /// does not fire `on_scroll`.
    pub fn scrollByX(self: *ScrollView, delta: i32) bool {
        if (!self.scroll_x.scrollBy(delta)) return false;
        self.scroll_left = self.scroll_x.offset;
        self.apply();
        return true;
    }

    /// Scrolls to an absolute cell, clamped to the content. Programmatic: does
    /// not fire `on_scroll`.
    pub fn scrollTo(self: *ScrollView, cell: usize) bool {
        if (!self.scroll_y.scrollTo(cell)) return false;
        self.scroll_top = self.scroll_y.offset;
        self.apply();
        return true;
    }

    pub fn scrollToX(self: *ScrollView, cell: usize) bool {
        if (!self.scroll_x.scrollTo(cell)) return false;
        self.scroll_left = self.scroll_x.offset;
        self.apply();
        return true;
    }

    /// Sizes an auto-sized scrollable box without exposing the scrollbar
    /// width. `has_bar` is the caller's overflow decision; the bar is
    /// reserved in its own column, and the content is narrowed only when the
    /// box is already at `max_width`.
    pub fn fitWidth(content_width: usize, border: usize, has_bar: bool, max_width: usize) WidthFit {
        const bar = if (has_bar) bar_width else 0;
        const border_total = border * 2;
        const body_max = @max(max_width -| border_total, 1);
        const body = @min(content_width + bar, body_max);
        return .{
            .width = body + border_total,
            .body_width = body,
            .content_width = body -| bar,
            .scrollbar = has_bar,
        };
    }

    /// Moves/resizes the viewport. Scrollbars are created at `init`; callers
    /// that toggle overflow after construction re-create the view.
    pub fn setViewportRect(self: *ScrollView, left: f64, top: f64, width: usize, height: usize) void {
        const vertical_bar: usize = if (self.has_scrollbar) self.scrollbar_width else 0;
        const horizontal_bar: usize = if (self.has_horizontal_scrollbar) self.horizontal_scrollbar_height else 0;
        const viewport_width = @max(1, width -| vertical_bar);
        const viewport_height = @max(1, height -| horizontal_bar);

        var root_style = self.root.style();
        root_style.left = .{ .cells = @floatCast(left) };
        root_style.top = .{ .cells = @floatCast(top) };
        root_style.width = .{ .cells = @floatFromInt(width) };
        root_style.height = .{ .cells = @floatFromInt(height) };
        self.root.setStyle(root_style) catch {};

        var viewport_style = self.viewport.style();
        viewport_style.width = .{ .cells = @floatFromInt(viewport_width) };
        viewport_style.height = .{ .cells = @floatFromInt(viewport_height) };
        self.viewport.setStyle(viewport_style) catch {};

        if (self.track) |track| {
            var track_style = track.style();
            track_style.left = .{ .cells = @floatFromInt(viewport_width) };
            track_style.height = .{ .cells = @floatFromInt(viewport_height) };
            track.setStyle(track_style) catch {};
        }
        if (self.horizontal_track) |track| {
            var track_style = track.style();
            track_style.top = .{ .cells = @floatFromInt(viewport_height) };
            track_style.width = .{ .cells = @floatFromInt(viewport_width) };
            track.setStyle(track_style) catch {};
        }

        self.viewport_width = viewport_width;
        self.viewport_height = viewport_height;
        self.content_width = viewport_width;
        self.left = left;
        self.top = top;
        self.width = width;
        self.height = height;
        self.scroll_x.setExtents(viewport_width, self.scroll_x.content);
        self.scroll_y.setExtents(viewport_height, self.scroll_y.content);
        self.scroll_left = self.scroll_x.offset;
        self.scroll_top = self.scroll_y.offset;
        self.thumb_height = verticalThumbHeight(viewport_height, self.scroll_y.content, self.round_thumb);
        self.thumb_width = horizontalThumbWidth(viewport_width, self.scroll_x.content);
        self.apply();
    }

    /// Shows or hides the vertical scrollbar without recreating the viewport
    /// or its content children. Row hosts call this when the viewport resize
    /// changes overflow; rows already mounted in the content node stay alive.
    /// The viewport is reflowed from the last outer rectangle so the content
    /// width loses or regains the scrollbar column immediately.
    pub fn setVerticalScrollbar(
        self: *ScrollView,
        visible: bool,
        track_color: ?Color,
        thumb_color: Color,
    ) !void {
        if (self.has_scrollbar == visible) {
            try self.applyScrollbarColors(track_color, thumb_color);
            return;
        }
        if (visible) {
            const track_node = try self.doc.createElement(.div);
            errdefer track_node.remove();
            try track_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(self.viewport_width) },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(self.scrollbar_width) },
                .height = .{ .cells = @floatFromInt(self.viewport_height) },
                .background = track_color,
            });
            if (self.handle_scrollbar) try track_node.addEventListener(.{
                .context = self,
                .mouse_down = onScrollbarMouse,
                .mouse_move = onScrollbarMouse,
                .mouse_up = onScrollbarMouse,
                .click = onScrollbarMouse,
                .pointer_cancel = onScrollbarMouse,
            });
            _ = try self.root.appendChild(track_node);
            const thumb_height = verticalThumbHeight(self.viewport_height, self.scroll_y.content, self.round_thumb);
            const thumb_node = try self.doc.createElement(.div);
            errdefer thumb_node.remove();
            try thumb_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(self.scrollbar_width) },
                .height = .{ .cells = @floatFromInt(thumb_height) },
                .background = thumb_color,
            });
            _ = try track_node.appendChild(thumb_node);
            self.track = track_node;
            self.thumb = thumb_node;
            self.has_scrollbar = true;
        } else {
            const track = self.track;
            if (self.scrollbar_drag) |drag| {
                if (track != null and drag.capture == track.?) track.?.releasePointerCapture();
                self.scrollbar_drag = null;
            }
            self.track = null;
            self.thumb = null;
            self.has_scrollbar = false;
            if (track) |node| node.remove();
        }
        self.setViewportRect(self.left, self.top, self.width, self.height);
    }

    /// Shows or hides the horizontal scrollbar without recreating the
    /// viewport or its content children. Mirrors `setVerticalScrollbar`; the
    /// viewport is reflowed from the last outer rectangle when the bar row is
    /// added or removed.
    pub fn setHorizontalScrollbar(
        self: *ScrollView,
        visible: bool,
        track_color: ?Color,
        thumb_color: Color,
    ) !void {
        if (self.has_horizontal_scrollbar == visible) {
            try self.applyHorizontalScrollbarColors(track_color, thumb_color);
            return;
        }
        if (visible) {
            const track_node = try self.doc.createElement(.div);
            errdefer track_node.remove();
            try track_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(self.viewport_height) },
                .width = .{ .cells = @floatFromInt(self.viewport_width) },
                .height = .{ .cells = @floatFromInt(self.horizontal_scrollbar_height) },
                .background = track_color,
            });
            _ = try self.root.appendChild(track_node);
            const thumb_width = horizontalThumbWidth(self.viewport_width, self.scroll_x.content);
            const thumb_node = try self.doc.createElement(.div);
            errdefer thumb_node.remove();
            try thumb_node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(thumb_width) },
                .height = .{ .cells = @floatFromInt(self.horizontal_scrollbar_height) },
                .background = thumb_color,
            });
            _ = try track_node.appendChild(thumb_node);
            self.horizontal_track = track_node;
            self.horizontal_thumb = thumb_node;
            self.has_horizontal_scrollbar = true;
        } else {
            const track = self.horizontal_track;
            self.horizontal_track = null;
            self.horizontal_thumb = null;
            self.has_horizontal_scrollbar = false;
            if (track) |node| node.remove();
        }
        self.setViewportRect(self.left, self.top, self.width, self.height);
    }

    fn applyHorizontalScrollbarColors(self: *ScrollView, track_color: ?Color, thumb_color: Color) !void {
        if (self.horizontal_track) |track| {
            var track_style = track.style();
            track_style.background = track_color;
            try track.setStyle(track_style);
        }
        if (self.horizontal_thumb) |thumb| {
            var thumb_style = thumb.style();
            thumb_style.background = thumb_color;
            try thumb.setStyle(thumb_style);
        }
    }

    fn applyScrollbarColors(self: *ScrollView, track_color: ?Color, thumb_color: Color) !void {
        if (self.track) |track| {
            var track_style = track.style();
            track_style.background = track_color;
            try track.setStyle(track_style);
        }
        if (self.thumb) |thumb| {
            var thumb_style = thumb.style();
            thumb_style.background = thumb_color;
            try thumb.setStyle(thumb_style);
        }
    }

    /// Updates both content extents. Scrollbars are created at `init`; a view
    /// that starts without overflow keeps its current node structure.
    pub fn setContentSize(self: *ScrollView, width: usize, height: usize) void {
        const content_width = @max(width, self.viewport_width);
        self.scroll_x.setExtents(self.viewport_width, content_width);
        self.scroll_y.setExtents(self.viewport_height, height);
        self.content_height = height;
        var content_style = self.content.style();
        content_style.width = .{ .cells = @floatFromInt(content_width) };
        content_style.height = .{ .cells = @floatFromInt(height) };
        self.content.setStyle(content_style) catch {};
        self.scroll_left = self.scroll_x.offset;
        self.scroll_top = self.scroll_y.offset;
        self.thumb_height = verticalThumbHeight(self.viewport_height, height, self.round_thumb);
        self.thumb_width = horizontalThumbWidth(self.viewport_width, content_width);
        self.apply();
    }

    pub fn verticalThumbTop(self: *const ScrollView) usize {
        const travel = self.viewport_height -| self.thumb_height;
        return if (self.maxScroll() == 0) 0 else (self.scroll_top * travel + (if (self.round_thumb) self.maxScroll() / 2 else 0)) / self.maxScroll();
    }

    /// Positions the thumb from a pointer row relative to the start of the track.
    /// Preserve the precise offset when multiple scroll positions share a cell.
    pub fn scrollThumbTo(self: *ScrollView, row: usize, grab: usize) void {
        const travel = self.viewport_height -| self.thumb_height;
        if (travel == 0) return;
        const top = @min(row -| grab, travel);
        if (top != self.verticalThumbTop()) {
            const bias = if (self.round_thumb) self.maxScroll() / 2 else 0;
            _ = self.scrollTo(((top * self.maxScroll() -| bias) + travel - 1) / travel);
        }
    }

    fn apply(self: *ScrollView) void {
        var content_style = self.content.style();
        content_style.translate_x = -@as(f32, @floatFromInt(self.scroll_left));
        content_style.translate_y = -@as(f32, @floatFromInt(self.scroll_top));
        self.content.setStyle(content_style) catch {};

        if (self.thumb) |thumb| {
            const thumb_top = self.verticalThumbTop();
            var thumb_style = thumb.style();
            thumb_style.top = .{ .cells = @floatFromInt(thumb_top) };
            thumb_style.height = .{ .cells = @floatFromInt(self.thumb_height) };
            thumb.setStyle(thumb_style) catch {};
        }

        if (self.horizontal_thumb) |thumb| {
            const travel = self.viewport_width -| self.thumb_width;
            const max_scroll = self.maxScrollX();
            const thumb_left = if (max_scroll == 0)
                0
            else
                self.scroll_left * travel / max_scroll;
            var thumb_style = thumb.style();
            thumb_style.left = .{ .cells = @floatFromInt(thumb_left) };
            thumb_style.width = .{ .cells = @floatFromInt(self.thumb_width) };
            thumb.setStyle(thumb_style) catch {};
        }
    }

    fn notify(self: *ScrollView) void {
        const callback = self.on_scroll orelse return;
        callback.callback(callback.context, self.scroll_left, self.scroll_top);
    }

    fn onWheel(context: ?*anyopaque, event: *dom.MouseEvent) void {
        const self: *ScrollView = @ptrCast(@alignCast(context orelse return));
        var changed = false;
        if (event.delta_x != 0 and self.scroll_x.scrollBy(event.delta_x)) {
            self.scroll_left = self.scroll_x.offset;
            changed = true;
        }
        if (event.delta_y != 0 and self.scroll_y.scrollBy(event.delta_y)) {
            self.scroll_top = self.scroll_y.offset;
            changed = true;
        }
        if (!changed) return;
        event.preventDefault();
        event.stopPropagation();
        self.apply();
        self.notify();
    }

    /// Vertical scrollbar pointer handling: clicks on the track center or page
    /// the slider, and dragging the slider tracks the pointer through document
    /// pointer capture even when it leaves the viewport.
    fn onScrollbarMouse(context: ?*anyopaque, event: *dom.MouseEvent) void {
        const self: *ScrollView = @ptrCast(@alignCast(context orelse return));
        const track = self.track orelse return;
        if (event.current_target != track) return;

        if (self.scrollbar_drag) |drag| {
            if (drag.capture != track) {
                self.scrollbar_drag = null;
            } else switch (event.kind) {
                .move => {
                    if (!track.hasPointerCapture()) {
                        self.scrollbar_drag = null;
                    } else {
                        const delta: i64 = @as(i64, @intCast(event.y)) - @as(i64, @intCast(drag.start_pointer_y));
                        const travel: i64 = @intCast(self.viewport_height -| self.thumb_height);
                        const target = std.math.clamp(@as(i64, @intCast(drag.start_thumb_top)) + delta, 0, travel);
                        const before = self.scroll_top;
                        self.scrollThumbTo(@intCast(target), 0);
                        if (self.scroll_top != before) self.notify();
                        event.preventDefault();
                        event.stopPropagation();
                        return;
                    }
                },
                .up, .click, .cancel => {
                    track.releasePointerCapture();
                    self.scrollbar_drag = null;
                    event.preventDefault();
                    event.stopPropagation();
                    return;
                },
                .down => {
                    track.releasePointerCapture();
                    self.scrollbar_drag = null;
                },
                else => return,
            }
        }

        if (event.kind != .down) return;
        if (!self.has_scrollbar) return;
        if (event.button != .left and event.button != .none) return;
        const track_rect = track.boundingRect();
        const track_top = track_rect.y.snap();
        if (event.y < track_top) return;
        const row = event.y - track_top;
        const thumb_top = self.verticalThumbTop();
        const on_thumb = row >= thumb_top and row < thumb_top + self.thumb_height;
        event.preventDefault();
        event.stopPropagation();
        const before = self.scroll_top;
        if (!on_thumb) {
            if (self.scroll_by_page) {
                const page: i64 = @intCast(self.viewport_height);
                const current: i64 = @intCast(self.scroll_top);
                const next = std.math.clamp(
                    current + (if (row < thumb_top) -page else page),
                    0,
                    @as(i64, @intCast(self.maxScroll())),
                );
                _ = self.scrollTo(@intCast(next));
            } else {
                self.scrollThumbTo(row, self.thumb_height / 2);
            }
        }
        track.setPointerCapture() catch {};
        if (track.hasPointerCapture()) {
            self.scrollbar_drag = .{
                .capture = track,
                .start_pointer_y = event.y,
                .start_thumb_top = self.verticalThumbTop(),
            };
        }
        if (self.scroll_top != before) self.notify();
    }
};

fn verticalThumbHeight(viewport_height: usize, content_height: usize, round_thumb: bool) usize {
    if (content_height <= viewport_height or viewport_height == 0) return 1;
    return @max(@as(usize, 1), (viewport_height * viewport_height + (if (round_thumb) content_height / 2 else 0)) / content_height);
}

fn horizontalThumbWidth(viewport_width: usize, content_width: usize) usize {
    if (content_width <= viewport_width or viewport_width == 0) return 1;
    return @max(@as(usize, 1), (viewport_width * viewport_width) / content_width);
}
