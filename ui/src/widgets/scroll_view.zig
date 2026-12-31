//! A manual two-axis scroll view: a clipped viewport, a translated content
//! box and optional proportional scrollbars.
//!
//! The terminal layout has no CSS `overflow: scroll`/`auto`: `overflow` is
//! only visible/hidden/clip, so views that can overflow use this helper. The
//! caller appends content to `contentNode()` in whole cells, sets the content
//! extents with `init`/`reconfigure`, and keeps the struct at a stable address
//! because the track/wheel listeners capture `self`. Retained owners
//! reconfigure in place so scrollbar nodes, theme colors and an active thumb
//! pointer capture survive rebuilds; theme selection follows upstream
//! `ScrollableElement` (`ScrollbarVisibility`, track/thumb/hover/active colors,
//! track paging and thumb dragging). The scrollbar width is owned by
//! `ScrollView`'s scrollbar API: `fitWidth` reserves it for an auto-sized box,
//! `contentWidth`/`optimalWidth` compute viewport-minus-bar widths, and callers
//! never add or subtract the bar themselves.
//! Scrollbar tracks handle pointer input without taking a keyboard hint.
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
const scroll = @import("scroll.zig");
const style = @import("../style/style.zig");

const Color = style.Color;
const Document = dom.Document;
const Node = dom.Node;
const ScrollWindow = scroll.ScrollWindow;

pub const default_track_color = Color{ .r = 34, .g = 36, .b = 46 };
pub const default_thumb_color = Color{ .r = 96, .g = 102, .b = 128 };
pub const default_hover_color = Color{ .r = 160, .g = 160, .b = 160 };
pub const default_active_color = Color{ .r = 200, .g = 200, .b = 200 };

/// Port of `ScrollbarVisibility` from `src/vs/base/common/scrollable.ts`.
pub const ScrollbarVisibility = enum {
    auto,
    hidden,
    visible,
};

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
    /// Optional logical-pixel bounds for GUI hosts that size a scroll view in
    /// CSS pixels instead of terminal cells.
    left_px: ?f32 = null,
    top_px: ?f32 = null,
    width_px: ?f32 = null,
    height_px: ?f32 = null,
    content_height_px: ?f32 = null,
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
    always_consume_mouse_wheel: bool = false,
    /// Upstream `ScrollableElement.options.scrollByPage`: a track press pages
    /// by the viewport height instead of centering the slider.
    scroll_by_page: bool = false,
    /// Port of `ScrollableElement.options.vertical` / `horizontal`.
    vertical_visibility: ScrollbarVisibility = .visible,
    horizontal_visibility: ScrollbarVisibility = .visible,
    /// Upstream `ScrollableElement` wheel options. `wheel_scroll_scale`
    /// converts terminal wheel notches to rows (lists use 3).
    wheel_scroll_sensitivity: f64 = 1,
    fast_scroll_sensitivity: f64 = 5,
    wheel_scroll_scale: f64 = 1,
    scroll_predominant_axis: bool = false,
    background: ?Color = null,
    track_color: ?Color = null,
    thumb_color: Color = default_thumb_color,
    thumb_hover_color: ?Color = null,
    thumb_active_color: ?Color = null,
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
    /// Sub-cell logical pixel offset for smooth trackpad scrolling in GUI mode.
    scroll_px_y: f64 = 0,
    scroll_px_x: f64 = 0,
    gui_width_px: ?f32 = null,
    gui_height_px: ?f32 = null,
    gui_content_height_px: ?f32 = null,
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
    always_consume_mouse_wheel: bool = false,
    scrollbar_drag: ?ScrollbarDrag = null,
    vertical_visibility: ScrollbarVisibility = .visible,
    horizontal_visibility: ScrollbarVisibility = .visible,
    scrollbar_raw_visible: bool = true,
    scrollbar_mouse_over: bool = false,
    scrollbar_hovered: bool = false,
    track_color: ?Color = null,
    thumb_color: Color = default_thumb_color,
    thumb_hover_color: ?Color = null,
    thumb_active_color: ?Color = null,
    wheel_scroll_sensitivity: f64 = 1,
    fast_scroll_sensitivity: f64 = 5,
    wheel_scroll_scale: f64 = 1,
    scroll_predominant_axis: bool = false,

    const ScrollbarDrag = struct {
        capture: *Node,
        start_pointer_y: usize,
        start_thumb_top: usize,
        start_pointer_px_y: f64 = 0,
        start_scroll_px_y: f64 = 0,
    };

    /// Creates the viewport/content/scrollbar nodes under `parent`. The caller
    /// must keep `self` alive while the document exists.
    pub fn init(self: *ScrollView, doc: *Document, parent: *Node, options: Options) !void {
        const requested_width = if (options.content_width == 0)
            0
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

        const is_gui = doc.viewport.mode == .gui;
        const cell_w: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
        const cell_h: f32 = @max(1.0, @as(f32, @floatCast(doc.viewport.cell_height.toFloat())));
        const gui_bar_w: f32 = 10.0;
        const gui_total_w: f32 = if (options.width_px) |w|
            w
        else if (options.width == doc.cols and options.left == 0)
            @floatCast(doc.viewport.width.toFloat())
        else
            @as(f32, @floatFromInt(options.width)) * cell_w;
        const gui_total_h: f32 = if (options.height_px) |h|
            h
        else if (options.height == doc.rows and options.top == 0)
            @floatCast(doc.viewport.height.toFloat())
        else
            @as(f32, @floatFromInt(options.height)) * cell_h;
        if (is_gui) {
            if (options.content_height_px) |ch| {
                has_vertical = options.scrollbar and ch > gui_total_h + 0.5;
            }
        }
        const gui_vp_w: f32 = @max(1.0, gui_total_w - (if (has_vertical) gui_bar_w else 0.0));
        const gui_vp_h: f32 = @max(1.0, gui_total_h - (if (has_horizontal) gui_bar_w else 0.0));

        const root = try doc.createElement(.div);
        try root.setStyle(.{
            .position = .absolute,
            .left = if (is_gui and options.left_px != null) .{ .px = options.left_px.? } else .{ .cells = @floatCast(options.left) },
            .top = if (is_gui and options.top_px != null) .{ .px = options.top_px.? } else .{ .cells = @floatCast(options.top) },
            .width = if (is_gui) .{ .px = gui_total_w } else .{ .cells = @floatFromInt(options.width) },
            .height = if (is_gui) .{ .px = gui_total_h } else .{ .cells = @floatFromInt(options.height) },
            .background = options.background,
        });
        _ = try parent.appendChild(root);

        const viewport = try doc.createElement(.div);
        try viewport.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = if (is_gui) .{ .px = gui_vp_w } else .{ .cells = @floatFromInt(viewport_width) },
            .height = if (is_gui) .{ .px = gui_vp_h } else .{ .cells = @floatFromInt(viewport_height) },
            .overflow = .clip,
        });
        _ = try root.appendChild(viewport);

        const content = try doc.createElement(.div);
        try content.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = if (is_gui and content_width <= viewport_width) .{ .px = gui_vp_w } else .{ .cells = @floatFromInt(content_width) },
            .height = if (is_gui and options.content_height_px != null) .{ .px = options.content_height_px.? } else .{ .cells = @floatFromInt(options.content_height) },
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
                .left = if (is_gui) .{ .px = gui_vp_w } else .{ .cells = @floatFromInt(viewport_width) },
                .top = .{ .cells = 0 },
                .width = if (is_gui) .{ .px = gui_bar_w } else .{ .cells = @floatFromInt(options.scrollbar_width) },
                .height = if (is_gui) .{ .px = gui_vp_h } else .{ .cells = @floatFromInt(viewport_height) },
                .background = options.track_color,
                .pointer = .default,
            });
            if (options.handle_scrollbar) try self.bindScrollbarMouse(track_node);
            _ = try root.appendChild(track_node);
            track = track_node;

            const thumb_height = verticalThumbHeight(viewport_height, options.content_height, options.round_thumb);
            const thumb_node = try doc.createElement(.div);
            try thumb_node.setStyle(.{
                .position = .absolute,
                .left = if (is_gui) .{ .px = gui_thumb_left } else .{ .cells = 0 },
                .top = if (is_gui) .{ .px = 1.0 } else .{ .cells = 0 },
                .width = if (is_gui) .{ .px = gui_thumb_width } else .{ .cells = @floatFromInt(options.scrollbar_width) },
                .height = if (is_gui) .{ .px = 32.0 } else .{ .cells = @floatFromInt(thumb_height) },
                .background = options.thumb_color,
                .border_radius = if (is_gui) style.CornerRadiiDecl.all(2) else null,
                .pointer = .default,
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
            .scroll_px_y = @as(f64, @floatFromInt(scroll_y.offset)) * doc.viewport.cell_height.toFloat(),
            .scroll_px_x = @as(f64, @floatFromInt(scroll_x.offset)) * doc.viewport.cell_width.toFloat(),
            .gui_width_px = options.width_px,
            .gui_height_px = options.height_px,
            .gui_content_height_px = options.content_height_px,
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
            .always_consume_mouse_wheel = options.always_consume_mouse_wheel,
            .vertical_visibility = options.vertical_visibility,
            .horizontal_visibility = options.horizontal_visibility,
            .scrollbar_raw_visible = options.vertical_visibility != .hidden,
            .track_color = options.track_color,
            .thumb_color = options.thumb_color,
            .thumb_hover_color = options.thumb_hover_color,
            .thumb_active_color = options.thumb_active_color,
            .wheel_scroll_sensitivity = options.wheel_scroll_sensitivity,
            .fast_scroll_sensitivity = options.fast_scroll_sensitivity,
            .wheel_scroll_scale = options.wheel_scroll_scale,
            .scroll_predominant_axis = options.scroll_predominant_axis,
        };
        if (has_vertical or has_horizontal) try root.addEventListener(.{
            .context = self,
            .mouse_enter = onRootMouse,
            .mouse_leave = onRootMouse,
        });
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

    pub fn isScrollbarDragging(self: *const ScrollView) bool {
        return self.scrollbar_drag != null;
    }

    pub fn isScrollbarHovered(self: *const ScrollView) bool {
        return self.scrollbar_hovered;
    }

    /// Width of the horizontal viewport (excludes the vertical scrollbar).
    pub fn viewportWidth(self: *const ScrollView) usize {
        return self.content_width;
    }

    /// Width available to list content after reserving the vertical bar.
    pub fn contentWidth(total_width: usize, rows: usize, content_rows: usize) usize {
        if (!hasScrollbar(rows, content_rows) or total_width <= bar_width) return total_width;
        return total_width - bar_width;
    }

    /// Optimal width for a view whose widest content is `content_width`.
    pub fn optimalWidth(content_width: usize, rows: usize, content_rows: usize) usize {
        return content_width + if (hasScrollbar(rows, content_rows)) bar_width else 0;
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
        self.syncPixelScrollFromCells();
        self.apply();
        return true;
    }

    /// Scrolls by `delta` whole cells (positive scrolls right). Programmatic:
    /// does not fire `on_scroll`.
    pub fn scrollByX(self: *ScrollView, delta: i32) bool {
        if (!self.scroll_x.scrollBy(delta)) return false;
        self.scroll_left = self.scroll_x.offset;
        self.syncPixelScrollFromCells();
        self.apply();
        return true;
    }

    /// Scrolls to an absolute cell, clamped to the content. Programmatic: does
    /// not fire `on_scroll`.
    pub fn scrollTo(self: *ScrollView, cell: usize) bool {
        if (!self.scroll_y.scrollTo(cell)) return false;
        self.scroll_top = self.scroll_y.offset;
        self.syncPixelScrollFromCells();
        self.apply();
        return true;
    }

    pub fn scrollToX(self: *ScrollView, cell: usize) bool {
        if (!self.scroll_x.scrollTo(cell)) return false;
        self.scroll_left = self.scroll_x.offset;
        self.syncPixelScrollFromCells();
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

    const gui_scrollbar_width: f32 = 10.0;
    const gui_thumb_left: f32 = 1.0;
    const gui_thumb_width: f32 = gui_scrollbar_width - gui_thumb_left;

    /// Moves/resizes the viewport. Scrollbars are created at `init`; callers
    /// that toggle overflow after construction re-create the view.
    pub fn setViewportRect(self: *ScrollView, left: f64, top: f64, width: usize, height: usize) void {
        const is_gui = self.doc.viewport.mode == .gui;
        const vertical_bar: usize = if (self.has_scrollbar) self.scrollbar_width else 0;
        const horizontal_bar: usize = if (self.has_horizontal_scrollbar) self.horizontal_scrollbar_height else 0;
        const viewport_width = @max(1, width -| vertical_bar);
        const viewport_height = @max(1, height -| horizontal_bar);

        self.viewport_width = viewport_width;
        self.viewport_height = viewport_height;
        self.content_width = viewport_width;
        self.left = left;
        self.top = top;
        self.width = width;
        self.height = height;

        if (is_gui) {
            const gui_total_w = self.guiTotalWidthPx();
            const gui_total_h = self.guiTotalHeightPx();
            const gui_vp_w = self.guiViewportWidthPx();
            const gui_vp_h = self.guiViewportHeightPx();

            var root_style = self.root.style();
            root_style.left = .{ .cells = @floatCast(left) };
            root_style.top = .{ .cells = @floatCast(top) };
            root_style.width = .{ .px = gui_total_w };
            root_style.height = .{ .px = gui_total_h };
            self.root.setStyle(root_style) catch {};

            var viewport_style = self.viewport.style();
            viewport_style.width = .{ .px = gui_vp_w };
            viewport_style.height = .{ .px = gui_vp_h };
            self.viewport.setStyle(viewport_style) catch {};

            if (self.track) |track| {
                var track_style = track.style();
                track_style.left = .{ .px = gui_vp_w };
                track_style.width = .{ .px = gui_scrollbar_width };
                track_style.height = .{ .px = gui_vp_h };
                track.setStyle(track_style) catch {};
            }
            if (self.horizontal_track) |track| {
                var track_style = track.style();
                track_style.top = .{ .px = gui_vp_h };
                track_style.width = .{ .px = gui_vp_w };
                track_style.height = .{ .px = gui_scrollbar_width };
                track.setStyle(track_style) catch {};
            }
        } else {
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
        }

        self.scroll_x.setExtents(viewport_width, self.scroll_x.content);
        self.scroll_y.setExtents(viewport_height, self.scroll_y.content);
        self.scroll_left = self.scroll_x.offset;
        self.scroll_top = self.scroll_y.offset;
        self.syncPixelScrollFromCells();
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
            self.applyScrollbarVisibility();
            return;
        }
        if (visible) {
            const is_gui = self.doc.viewport.mode == .gui;
            const track_node = try self.doc.createElement(.div);
            errdefer track_node.remove();
            try track_node.setStyle(.{
                .position = .absolute,
                .left = if (is_gui) .{ .px = self.guiViewportWidthPx() } else .{ .cells = @floatFromInt(self.viewport_width) },
                .top = .{ .cells = 0 },
                .width = if (is_gui) .{ .px = gui_scrollbar_width } else .{ .cells = @floatFromInt(self.scrollbar_width) },
                .height = if (is_gui) .{ .px = self.guiViewportHeightPx() } else .{ .cells = @floatFromInt(self.viewport_height) },
                .background = track_color,
                .pointer = .default,
            });
            if (self.handle_scrollbar) try self.bindScrollbarMouse(track_node);
            _ = try self.root.appendChild(track_node);
            const thumb_height = verticalThumbHeight(self.viewport_height, self.scroll_y.content, self.round_thumb);
            const thumb_node = try self.doc.createElement(.div);
            errdefer thumb_node.remove();
            try thumb_node.setStyle(.{
                .position = .absolute,
                .left = if (is_gui) .{ .px = gui_thumb_left } else .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = if (is_gui) .{ .px = gui_thumb_width } else .{ .cells = @floatFromInt(self.scrollbar_width) },
                .height = .{ .cells = @floatFromInt(thumb_height) },
                .background = thumb_color,
                .border_radius = if (is_gui) style.CornerRadiiDecl.all(2) else null,
                .pointer = .default,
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
        self.track_color = track_color;
        self.thumb_color = thumb_color;
        try self.applyCurrentScrollbarColors();
    }

    fn applyCurrentScrollbarColors(self: *ScrollView) !void {
        if (self.track) |track| {
            var track_style = track.style();
            track_style.background = self.track_color;
            try track.setStyle(track_style);
        }
        if (self.thumb) |thumb| {
            var thumb_style = thumb.style();
            thumb_style.background = self.currentThumbColor();
            try thumb.setStyle(thumb_style);
        }
    }

    fn currentThumbColor(self: *const ScrollView) Color {
        if (self.scrollbar_drag != null) {
            return self.thumb_active_color orelse self.thumb_hover_color orelse self.thumb_color;
        }
        if (self.scrollbar_hovered) {
            return self.thumb_hover_color orelse self.thumb_color;
        }
        return self.thumb_color;
    }

    /// Updates the vertical/horizontal scrollbar colors without rebuilding
    /// the scrollbar nodes, so pointer capture and focus survive theme changes.
    pub fn setScrollbarColors(self: *ScrollView, track_color: ?Color, thumb_color: Color, hover_color: ?Color, active_color: ?Color) void {
        self.track_color = track_color;
        self.thumb_color = thumb_color;
        self.thumb_hover_color = hover_color;
        self.thumb_active_color = active_color;
        self.applyCurrentScrollbarColors() catch {};
        self.applyHorizontalScrollbarColors(track_color, thumb_color) catch {};
        self.applyScrollbarVisibility();
    }

    /// Shows or hides the bar while keeping its column reserved and its nodes
    /// intact, matching ScrollableElement's visible/invisible classes.
    pub fn setScrollbarVisible(self: *ScrollView, visible: bool) void {
        self.scrollbar_raw_visible = visible;
        self.applyScrollbarVisibility();
    }

    pub fn setScrollbarHovered(self: *ScrollView, hovered: bool) void {
        if (self.scrollbar_hovered == hovered) return;
        self.scrollbar_hovered = hovered;
        self.applyCurrentScrollbarColors() catch {};
    }

    pub fn setVisibility(self: *ScrollView, vertical_visibility: ScrollbarVisibility, horizontal_visibility: ScrollbarVisibility) void {
        self.vertical_visibility = vertical_visibility;
        self.horizontal_visibility = horizontal_visibility;
        if (vertical_visibility == .hidden) self.scrollbar_raw_visible = false;
        self.applyScrollbarVisibility();
    }

    /// Updates both content extents. Scrollbars are created at `init`; a view
    /// that starts without overflow keeps its current node structure.
    pub fn setContentSize(self: *ScrollView, width: usize, height: usize) void {
        const content_width = @max(width, self.viewport_width);
        self.scroll_x.setExtents(self.viewport_width, content_width);
        self.scroll_y.setExtents(self.viewport_height, height);
        self.content_height = height;
        var content_style = self.content.style();
        if (self.doc.viewport.mode == .gui and content_width <= self.viewport_width) {
            content_style.width = .{ .px = self.guiViewportWidthPx() };
        } else {
            content_style.width = .{ .cells = @floatFromInt(content_width) };
        }
        content_style.height = .{ .cells = @floatFromInt(height) };
        self.content.setStyle(content_style) catch {};
        self.scroll_left = self.scroll_x.offset;
        self.scroll_top = self.scroll_y.offset;
        self.syncPixelScrollFromCells();
        self.thumb_height = verticalThumbHeight(self.viewport_height, height, self.round_thumb);
        self.thumb_width = horizontalThumbWidth(self.viewport_width, content_width);
        self.apply();
    }

    pub fn scrollPxY(self: *const ScrollView) f64 {
        return self.scroll_px_y;
    }

    pub fn scrollToPxY(self: *ScrollView, px: f64) bool {
        const clamped = std.math.clamp(px, 0.0, self.guiMaxScrollPxY());
        if (clamped == self.scroll_px_y) return false;
        self.scroll_px_y = clamped;
        const cell_h = @max(1.0, self.doc.viewport.cell_height.toFloat());
        self.scroll_top = @intFromFloat(@round(clamped / cell_h));
        self.scroll_y.offset = @min(self.scroll_top, self.scroll_y.maxOffset());
        self.apply();
        return true;
    }

    pub fn ensureVisiblePx(self: *ScrollView, top_px: f64, bottom_px: f64, padding_px: f64) bool {
        const view_h: f64 = self.guiViewportHeightPx();
        if (view_h <= 0.0) return false;
        var next = self.scroll_px_y;
        if (top_px < next + padding_px) {
            next = @max(0.0, top_px - padding_px);
        } else if (bottom_px > next + view_h - padding_px) {
            next = bottom_px - view_h + padding_px;
        }
        return self.scrollToPxY(next);
    }

    fn guiTotalWidthPx(self: *const ScrollView) f32 {
        const cell_w: f32 = @max(1.0, @as(f32, @floatCast(self.doc.viewport.cell_width.toFloat())));
        return if (self.gui_width_px) |w|
            w
        else if (self.width == self.doc.cols and self.left == 0)
            @floatCast(self.doc.viewport.width.toFloat())
        else
            @as(f32, @floatFromInt(self.width)) * cell_w;
    }

    fn guiTotalHeightPx(self: *const ScrollView) f32 {
        const cell_h: f32 = @max(1.0, @as(f32, @floatCast(self.doc.viewport.cell_height.toFloat())));
        return if (self.gui_height_px) |h|
            h
        else if (self.height == self.doc.rows and self.top == 0)
            @floatCast(self.doc.viewport.height.toFloat())
        else
            @as(f32, @floatFromInt(self.height)) * cell_h;
    }

    pub fn guiViewportWidthPx(self: *const ScrollView) f32 {
        return @max(1.0, self.guiTotalWidthPx() - (if (self.has_scrollbar) gui_scrollbar_width else 0.0));
    }

    fn guiViewportHeightPx(self: *const ScrollView) f32 {
        return @max(1.0, self.guiTotalHeightPx() - (if (self.has_horizontal_scrollbar) gui_scrollbar_width else 0.0));
    }

    fn guiContentHeightPx(self: *const ScrollView) f64 {
        if (self.gui_content_height_px) |ch| return ch;
        const cell_h = @max(1.0, self.doc.viewport.cell_height.toFloat());
        return @as(f64, @floatFromInt(self.content_height)) * cell_h;
    }

    fn guiMaxScrollPxY(self: *const ScrollView) f64 {
        if (self.gui_content_height_px != null or self.gui_height_px != null) {
            return @max(0.0, self.guiContentHeightPx() - @as(f64, self.guiViewportHeightPx()));
        }
        const cell_h = @max(1.0, self.doc.viewport.cell_height.toFloat());
        return @as(f64, @floatFromInt(self.maxScroll())) * cell_h;
    }

    fn guiThumbMetrics(self: *const ScrollView) struct { top: f64, height: f64, travel: f64, inset: f64 } {
        const inset_y: f64 = 1.0;
        const track_h: f64 = self.guiViewportHeightPx();
        const usable_h: f64 = @max(12.0, track_h - inset_y * 2.0);
        const content_h = self.guiContentHeightPx();
        const visible_ratio = if (content_h <= 0.0)
            1.0
        else
            std.math.clamp(track_h / content_h, 0.0, 1.0);
        const thumb_h: f64 = @max(24.0, @min(usable_h, usable_h * visible_ratio));
        const travel: f64 = @max(0.0, usable_h - thumb_h);
        const max_px = self.guiMaxScrollPxY();
        const ratio = if (max_px <= 0.0) 0.0 else std.math.clamp(self.scroll_px_y / max_px, 0.0, 1.0);
        return .{ .top = inset_y + ratio * travel, .height = thumb_h, .travel = travel, .inset = inset_y };
    }

    /// Reconfigures an existing ScrollView in place, keeping its viewport,
    /// scrollbar nodes and pointer capture alive. Used by retained owners such
    /// as the Settings editor and QuickPick.
    pub fn reconfigure(self: *ScrollView, options: Options) !void {
        self.scrollbar_width = options.scrollbar_width;
        self.horizontal_scrollbar_height = options.horizontal_scrollbar_height;
        self.round_thumb = options.round_thumb;
        self.handle_scrollbar = options.handle_scrollbar;
        self.scroll_by_page = options.scroll_by_page;
        self.always_consume_mouse_wheel = options.always_consume_mouse_wheel;
        self.vertical_visibility = options.vertical_visibility;
        self.horizontal_visibility = options.horizontal_visibility;
        self.wheel_scroll_sensitivity = options.wheel_scroll_sensitivity;
        self.fast_scroll_sensitivity = options.fast_scroll_sensitivity;
        self.wheel_scroll_scale = options.wheel_scroll_scale;
        self.scroll_predominant_axis = options.scroll_predominant_axis;
        self.on_scroll = options.on_scroll;

        const requested_width = if (options.content_width == 0)
            0
        else
            options.content_width;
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

        if (self.has_scrollbar != has_vertical) {
            try self.setVerticalScrollbar(has_vertical, options.track_color, options.thumb_color);
        } else {
            try self.applyScrollbarColors(options.track_color, options.thumb_color);
        }
        if (self.has_horizontal_scrollbar != has_horizontal) {
            try self.setHorizontalScrollbar(has_horizontal, options.track_color, options.thumb_color);
        } else {
            try self.applyHorizontalScrollbarColors(options.track_color, options.thumb_color);
        }
        self.setViewportRect(options.left, options.top, options.width, options.height);
        var root_style = self.root.style();
        root_style.background = options.background;
        root_style.display = .block;
        self.root.setStyle(root_style) catch {};
        const content_width = @max(requested_width, self.viewport_width);
        self.setContentSize(content_width, options.content_height);
        self.setScrollbarColors(options.track_color, options.thumb_color, options.thumb_hover_color, options.thumb_active_color);
        self.setVisibility(options.vertical_visibility, options.horizontal_visibility);
        _ = self.scrollTo(options.initial_scroll);
        _ = self.scrollToX(options.initial_scroll_left);
    }

    /// Hides a retained scroll view without removing its nodes.
    pub fn setHidden(self: *ScrollView, hidden: bool) void {
        var root_style = self.root.style();
        root_style.display = if (hidden) .none else .block;
        self.root.setStyle(root_style) catch {};
    }

    pub fn verticalThumbTop(self: *const ScrollView) usize {
        const travel = self.viewport_height -| self.thumb_height;
        const bias = if (self.round_thumb) self.maxScroll() / 2 else 0;
        return if (self.maxScroll() == 0) 0 else (self.scroll_top * travel + bias) / self.maxScroll();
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

    fn syncPixelScrollFromCells(self: *ScrollView) void {
        const cell_h = @max(1.0, self.doc.viewport.cell_height.toFloat());
        const cell_w = @max(1.0, self.doc.viewport.cell_width.toFloat());
        self.scroll_px_y = @as(f64, @floatFromInt(self.scroll_top)) * cell_h;
        self.scroll_px_x = @as(f64, @floatFromInt(self.scroll_left)) * cell_w;
    }

    fn apply(self: *ScrollView) void {
        var content_style = self.content.style();
        if (self.doc.viewport.mode == .gui) {
            const cell_w = @max(1.0, self.doc.viewport.cell_width.toFloat());
            const cell_h = @max(1.0, self.doc.viewport.cell_height.toFloat());
            const max_px_x = @as(f64, @floatFromInt(self.maxScrollX())) * cell_w;
            const max_px_y = self.guiMaxScrollPxY();
            self.scroll_px_x = std.math.clamp(self.scroll_px_x, 0.0, max_px_x);
            self.scroll_px_y = std.math.clamp(self.scroll_px_y, 0.0, max_px_y);
            content_style.translate_x = -@as(f32, @floatCast(self.scroll_px_x / cell_w));
            content_style.translate_y = -@as(f32, @floatCast(self.scroll_px_y / cell_h));
        } else {
            content_style.translate_x = -@as(f32, @floatFromInt(self.scroll_left));
            content_style.translate_y = -@as(f32, @floatFromInt(self.scroll_top));
        }
        self.content.setStyle(content_style) catch {};

        if (self.thumb) |thumb| {
            var thumb_style = thumb.style();
            if (self.doc.viewport.mode == .gui) {
                const tm = self.guiThumbMetrics();
                thumb_style.top = .{ .px = @floatCast(tm.top) };
                thumb_style.height = .{ .px = @floatCast(tm.height) };
                thumb_style.left = .{ .px = gui_thumb_left };
                thumb_style.width = .{ .px = gui_thumb_width };
                thumb_style.border_radius = style.CornerRadiiDecl.all(2);
            } else {
                thumb_style.top = .{ .cells = @floatFromInt(self.verticalThumbTop()) };
                thumb_style.height = .{ .cells = @floatFromInt(self.thumb_height) };
            }
            thumb_style.background = self.currentThumbColor();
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
        self.applyScrollbarVisibility();
        self.applyCurrentScrollbarColors() catch {};
    }

    fn scrollbarVisibleFor(self: *const ScrollView, visibility: ScrollbarVisibility, needed: bool) bool {
        return switch (visibility) {
            .hidden => false,
            .visible => needed,
            .auto => needed and self.scrollbar_raw_visible,
        };
    }

    fn applyScrollbarVisibility(self: *ScrollView) void {
        if (self.track) |track| {
            var style_value = track.style();
            const visible = self.scrollbarVisibleFor(self.vertical_visibility, self.has_scrollbar);
            style_value.display = if (visible) .block else .none;
            track.setStyle(style_value) catch {};
        }
        if (self.horizontal_track) |track| {
            var style_value = track.style();
            const visible = self.scrollbarVisibleFor(self.horizontal_visibility, self.has_horizontal_scrollbar);
            style_value.display = if (visible) .block else .none;
            track.setStyle(style_value) catch {};
        }
    }

    fn reveal(self: *ScrollView) void {
        if (self.vertical_visibility == .auto) {
            self.scrollbar_raw_visible = true;
        }
        self.applyScrollbarVisibility();
    }

    fn hideIfAuto(self: *ScrollView) void {
        if (self.vertical_visibility == .auto and !self.scrollbar_mouse_over and self.scrollbar_drag == null) {
            self.scrollbar_raw_visible = false;
            self.applyScrollbarVisibility();
        }
    }

    fn onRootMouse(context: ?*anyopaque, event: *dom.MouseEvent) void {
        const self: *ScrollView = @ptrCast(@alignCast(context orelse return));
        switch (event.kind) {
            .move => {
                if (event.boundary == .enter) {
                    self.scrollbar_mouse_over = true;
                    self.reveal();
                } else if (event.boundary == .leave) {
                    self.scrollbar_mouse_over = false;
                    self.hideIfAuto();
                }
            },
            else => {},
        }
    }

    fn notify(self: *ScrollView) void {
        const callback = self.on_scroll orelse return;
        callback.callback(callback.context, self.scroll_left, self.scroll_top);
    }

    fn wheelCells(self: *const ScrollView, delta: i32, event: *const dom.MouseEvent) i32 {
        if (delta == 0) return 0;
        const fast: f64 = if (event.mods.alt) self.fast_scroll_sensitivity else 1;
        const value = @as(f64, @floatFromInt(delta)) * self.wheel_scroll_scale * self.wheel_scroll_sensitivity * fast;
        const rounded = if (value > 0) @ceil(value) else @floor(value);
        if (rounded > std.math.maxInt(i32)) return std.math.maxInt(i32);
        if (rounded < std.math.minInt(i32)) return std.math.minInt(i32);
        return @intFromFloat(rounded);
    }

    pub fn handleWheel(self: *ScrollView, event: *const dom.MouseEvent) bool {
        if (self.doc.viewport.mode == .gui and event.wheel_mode == .pixel) {
            const cell_w = @max(1.0, self.doc.viewport.cell_width.toFloat());
            const cell_h = @max(1.0, self.doc.viewport.cell_height.toFloat());
            const max_px_x = @as(f64, @floatFromInt(self.maxScrollX())) * cell_w;
            const max_px_y = self.guiMaxScrollPxY();
            const fast: f64 = if (event.mods.alt) self.fast_scroll_sensitivity else 1.0;
            var dx: f64 = @as(f64, event.wheel_delta_x_px) * self.wheel_scroll_sensitivity * fast;
            var dy: f64 = @as(f64, event.wheel_delta_y_px) * self.wheel_scroll_sensitivity * fast;
            if (self.scroll_predominant_axis and dx != 0 and dy != 0) {
                if (@abs(dy) >= @abs(dx)) dx = 0 else dy = 0;
            }
            const next_x = std.math.clamp(self.scroll_px_x + dx, 0.0, max_px_x);
            const next_y = std.math.clamp(self.scroll_px_y + dy, 0.0, max_px_y);
            const changed = next_x != self.scroll_px_x or next_y != self.scroll_px_y;
            if (changed) {
                self.scroll_px_x = next_x;
                self.scroll_px_y = next_y;
                self.scroll_left = @intFromFloat(@round(next_x / cell_w));
                self.scroll_top = @intFromFloat(@round(next_y / cell_h));
                self.scroll_x.offset = @min(self.scroll_left, self.scroll_x.maxOffset());
                self.scroll_y.offset = @min(self.scroll_top, self.scroll_y.maxOffset());
                self.reveal();
                self.apply();
                self.notify();
            }
            return changed;
        }
        var changed = false;
        var delta_x = event.delta_x;
        var delta_y = event.delta_y;
        if (self.scroll_predominant_axis and delta_x != 0 and delta_y != 0) {
            if (@abs(delta_y) >= @abs(delta_x)) delta_x = 0 else delta_y = 0;
        }
        if (delta_x != 0 and self.scroll_x.scrollBy(self.wheelCells(delta_x, event))) {
            self.scroll_left = self.scroll_x.offset;
            changed = true;
        }
        if (delta_y != 0 and self.scroll_y.scrollBy(self.wheelCells(delta_y, event))) {
            self.scroll_top = self.scroll_y.offset;
            changed = true;
        }
        if (changed) {
            self.syncPixelScrollFromCells();
            self.reveal();
            self.apply();
            self.notify();
        }
        return changed;
    }

    fn onWheel(context: ?*anyopaque, event: *dom.MouseEvent) void {
        const self: *ScrollView = @ptrCast(@alignCast(context orelse return));
        const changed = self.handleWheel(event);
        if (changed or self.always_consume_mouse_wheel) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn bindScrollbarMouse(self: *ScrollView, track: *Node) !void {
        try track.setAttribute("data-hint-ignore-self", "");
        try track.addEventListener(.{
            .context = self,
            .mouse_down = onScrollbarMouse,
            .mouse_move = onScrollbarMouse,
            .mouse_up = onScrollbarMouse,
            .click = onScrollbarMouse,
            .pointer_cancel = onScrollbarMouse,
            .mouse_enter = onScrollbarMouse,
            .mouse_leave = onScrollbarMouse,
        });
    }

    /// Vertical scrollbar pointer handling: clicks on the track center or page
    /// the slider, and dragging the slider tracks the pointer through document
    /// pointer capture even when it leaves the viewport.
    fn onScrollbarMouse(context: ?*anyopaque, event: *dom.MouseEvent) void {
        const self: *ScrollView = @ptrCast(@alignCast(context orelse return));
        const track = self.track orelse return;
        if (event.current_target != track) return;

        if (event.kind == .move and event.boundary == .leave) {
            self.scrollbar_hovered = false;
            self.applyCurrentScrollbarColors() catch {};
            return;
        }
        if (event.kind == .move and event.boundary == .enter) {
            self.scrollbar_hovered = false;
            return;
        }
        if (self.doc.viewport.mode == .gui and event.has_client_coords) {
            self.handleScrollbarMouseGui(track, event);
            return;
        }
        if (event.kind == .move and self.scrollbar_drag == null) {
            const track_rect = track.boundingRect();
            const track_top = track_rect.y.div(self.doc.viewport.cell_height).snap();
            const row = event.y -| track_top;
            const thumb_top = self.verticalThumbTop();
            const hovered = row >= thumb_top and row < thumb_top + self.thumb_height;
            if (hovered != self.scrollbar_hovered) {
                self.scrollbar_hovered = hovered;
                self.applyCurrentScrollbarColors() catch {};
            }
        }

        if (self.scrollbar_drag) |drag| {
            if (drag.capture != track) {
                self.scrollbar_drag = null;
            } else switch (event.kind) {
                .move => {
                    if (!track.hasPointerCapture()) {
                        self.scrollbar_drag = null;
                    } else {
                        const delta: i64 = @as(i64, @intCast(event.y)) - @as(i64, @intCast(drag.start_pointer_y));
                        const ratio = self.verticalSliderRatio();
                        const desired: i64 = if (ratio == 0)
                            @intCast(drag.start_thumb_top)
                        else
                            @intFromFloat(@round((@as(f64, @floatFromInt(drag.start_thumb_top)) + @as(f64, @floatFromInt(delta))) / ratio));
                        const target_scroll = std.math.clamp(desired, 0, @as(i64, @intCast(self.maxScroll())));
                        const before = self.scroll_top;
                        _ = self.scrollTo(@intCast(target_scroll));
                        if (self.scroll_top != before) self.notify();
                        event.preventDefault();
                        event.stopPropagation();
                        return;
                    }
                },
                .up, .click, .cancel => {
                    track.releasePointerCapture();
                    self.scrollbar_drag = null;
                    self.scrollbar_hovered = false;
                    self.applyCurrentScrollbarColors() catch {};
                    self.hideIfAuto();
                    event.preventDefault();
                    event.stopPropagation();
                    return;
                },
                .down => {
                    track.releasePointerCapture();
                    self.scrollbar_drag = null;
                    self.scrollbar_hovered = false;
                    self.applyCurrentScrollbarColors() catch {};
                },
                else => return,
            }
        }

        if (event.kind != .down) return;
        if (!self.has_scrollbar) return;
        if (event.button != .left and event.button != .none) return;
        const track_rect = track.boundingRect();
        const track_top = track_rect.y.div(self.doc.viewport.cell_height).snap();
        if (event.y < track_top) return;
        const row = event.y - track_top;
        const thumb_top = self.verticalThumbTop();
        const on_thumb = row >= thumb_top and row < thumb_top + self.thumb_height;
        event.preventDefault();
        event.stopPropagation();
        self.scrollbar_mouse_over = true;
        self.reveal();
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
                const ratio = self.verticalSliderRatio();
                if (ratio != 0) {
                    const offset = @as(f64, @floatFromInt(row)) + 0.5;
                    const desired_slider = offset - @as(f64, @floatFromInt(self.thumb_height)) / 2.0;
                    const desired = @round(desired_slider / ratio);
                    const next: i64 = std.math.clamp(@as(i64, @intFromFloat(desired)), 0, @as(i64, @intCast(self.maxScroll())));
                    _ = self.scrollTo(@intCast(next));
                }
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
        self.scrollbar_hovered = on_thumb;
        self.applyCurrentScrollbarColors() catch {};
        if (self.scroll_top != before) self.notify();
    }

    fn handleScrollbarMouseGui(self: *ScrollView, track: *Node, event: *dom.MouseEvent) void {
        const track_rect = track.boundingRect();
        const local_y = @as(f64, event.client_y) - track_rect.floatY();
        const tm = self.guiThumbMetrics();
        const max_px = self.guiMaxScrollPxY();

        if (event.kind == .move and self.scrollbar_drag == null) {
            const hovered = local_y >= tm.top and local_y < tm.top + tm.height;
            if (hovered != self.scrollbar_hovered) {
                self.scrollbar_hovered = hovered;
                self.applyCurrentScrollbarColors() catch {};
            }
            return;
        }

        if (self.scrollbar_drag) |drag| {
            if (drag.capture != track) {
                self.scrollbar_drag = null;
            } else switch (event.kind) {
                .move => {
                    if (!track.hasPointerCapture()) {
                        self.scrollbar_drag = null;
                    } else {
                        const delta_px = @as(f64, event.client_y) - drag.start_pointer_px_y;
                        const next_px = if (tm.travel <= 0.0)
                            drag.start_scroll_px_y
                        else
                            drag.start_scroll_px_y + delta_px * (max_px / tm.travel);
                        if (self.scrollToPxY(next_px)) self.notify();
                        event.preventDefault();
                        event.stopPropagation();
                        return;
                    }
                },
                .up, .click, .cancel => {
                    track.releasePointerCapture();
                    self.scrollbar_drag = null;
                    self.scrollbar_hovered = false;
                    self.applyCurrentScrollbarColors() catch {};
                    self.hideIfAuto();
                    event.preventDefault();
                    event.stopPropagation();
                    return;
                },
                .down => {
                    track.releasePointerCapture();
                    self.scrollbar_drag = null;
                    self.scrollbar_hovered = false;
                    self.applyCurrentScrollbarColors() catch {};
                },
                else => return,
            }
        }

        if (event.kind != .down or !self.has_scrollbar) return;
        if (event.button != .left and event.button != .none) return;
        const on_thumb = local_y >= tm.top and local_y < tm.top + tm.height;
        event.preventDefault();
        event.stopPropagation();
        self.scrollbar_mouse_over = true;
        self.reveal();
        if (!on_thumb and max_px > 0.0) {
            if (self.scroll_by_page) {
                const page: f64 = self.guiViewportHeightPx();
                const next = self.scroll_px_y + (if (local_y < tm.top) -page else page);
                if (self.scrollToPxY(next)) self.notify();
            } else if (tm.travel > 0.0) {
                const desired_top = local_y - tm.inset - tm.height * 0.5;
                const ratio = std.math.clamp(desired_top / tm.travel, 0.0, 1.0);
                if (self.scrollToPxY(ratio * max_px)) self.notify();
            }
        }
        track.setPointerCapture() catch {};
        if (track.hasPointerCapture()) {
            self.scrollbar_drag = .{
                .capture = track,
                .start_pointer_y = event.y,
                .start_thumb_top = self.verticalThumbTop(),
                .start_pointer_px_y = event.client_y,
                .start_scroll_px_y = self.scroll_px_y,
            };
        }
        self.scrollbar_hovered = true;
        self.applyCurrentScrollbarColors() catch {};
    }

    /// Coordinate-driven scrollbar pointer handling for owners/tests that
    /// call handleMouse directly instead of dispatching to the track node.
    pub fn handleScrollbarPointer(self: *ScrollView, row: usize, pointer_y: usize, event: *dom.MouseEvent) bool {
        if (!self.has_scrollbar) return false;
        if (self.scrollbar_drag) |drag| {
            if (event.kind == .move) {
                const delta: i64 = @as(i64, @intCast(pointer_y)) - @as(i64, @intCast(drag.start_pointer_y));
                const ratio = self.verticalSliderRatio();
                const desired: i64 = if (ratio == 0)
                    @intCast(drag.start_thumb_top)
                else
                    @intFromFloat(@round((@as(f64, @floatFromInt(drag.start_thumb_top)) + @as(f64, @floatFromInt(delta))) / ratio));
                const target_scroll = std.math.clamp(desired, 0, @as(i64, @intCast(self.maxScroll())));
                const before = self.scroll_top;
                _ = self.scrollTo(@intCast(target_scroll));
                if (self.scroll_top != before) self.notify();
                return true;
            }
            if (event.kind == .up or event.kind == .click or event.kind == .cancel) {
                if (drag.capture.hasPointerCapture()) drag.capture.releasePointerCapture();
                self.scrollbar_drag = null;
                self.scrollbar_hovered = false;
                self.applyCurrentScrollbarColors() catch {};
                self.hideIfAuto();
                return true;
            }
        }
        if (event.kind == .move) {
            const thumb_top = self.verticalThumbTop();
            const hovered = row >= thumb_top and row < thumb_top + self.thumb_height;
            if (hovered != self.scrollbar_hovered) {
                self.scrollbar_hovered = hovered;
                self.applyCurrentScrollbarColors() catch {};
            }
            return true;
        }
        if (event.kind != .down) return event.kind == .up or event.kind == .click or event.kind == .cancel;
        if (event.button != .left and event.button != .none) return false;
        const thumb_top = self.verticalThumbTop();
        const on_thumb = row >= thumb_top and row < thumb_top + self.thumb_height;
        self.scrollbar_mouse_over = true;
        self.reveal();
        const before = self.scroll_top;
        if (!on_thumb) {
            if (self.scroll_by_page) {
                const page: i64 = @intCast(self.viewport_height);
                const current: i64 = @intCast(self.scroll_top);
                const next = std.math.clamp(
                    if (row < thumb_top) current - page else current + page,
                    0,
                    @as(i64, @intCast(self.maxScroll())),
                );
                _ = self.scrollTo(@intCast(next));
            } else {
                const ratio = self.verticalSliderRatio();
                if (ratio != 0) {
                    const offset = @as(f64, @floatFromInt(row)) + 0.5;
                    const desired_slider = offset - @as(f64, @floatFromInt(self.thumb_height)) / 2.0;
                    const desired = @round(desired_slider / ratio);
                    const next: i64 = std.math.clamp(@as(i64, @intFromFloat(desired)), 0, @as(i64, @intCast(self.maxScroll())));
                    _ = self.scrollTo(@intCast(next));
                }
            }
        }
        if (self.track) |track| {
            track.setPointerCapture() catch {};
            if (track.hasPointerCapture()) {
                self.scrollbar_drag = .{
                    .capture = track,
                    .start_pointer_y = pointer_y,
                    .start_thumb_top = self.verticalThumbTop(),
                };
            }
        }
        self.scrollbar_hovered = on_thumb;
        self.applyCurrentScrollbarColors() catch {};
        if (self.scroll_top != before) self.notify();
        return true;
    }

    fn verticalSliderRatio(self: *const ScrollView) f64 {
        const area: f64 = @floatFromInt(self.viewport_height);
        const content: f64 = @floatFromInt(self.scroll_y.content);
        const visible: f64 = @floatFromInt(self.scroll_y.viewport);
        if (content <= visible) return 0;
        const representable = @max(@as(f64, 0), area);
        const slider_size: f64 = @floatFromInt(self.thumb_height);
        const travel = representable - slider_size;
        if (travel <= 0) return 0;
        return travel / (content - visible);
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
