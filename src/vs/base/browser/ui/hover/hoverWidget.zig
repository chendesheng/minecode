// Port of `src/vs/base/browser/ui/hover/hoverWidget.ts`.
// Native cell geometry replaces the browser's DomScrollableElement and pixel
// scrollbars. Both editor hover widgets use this shared container; the
// scrollable area is a `ui.ScrollView`, which owns the scrollbar width and
// paints the track/thumb without the hover computing any width.
const ui = @import("ui");
const css = @import("hoverWidget_css.zig");

pub const Theme = struct {
    background: ui.Color = .{ .r = 37, .g = 37, .b = 38 },
    border: ui.Color = .{ .r = 69, .g = 69, .b = 69 },
    foreground: ui.Color = .{ .r = 204, .g = 204, .b = 204 },
    scrollbar: ui.Color = .{ .r = 90, .g = 90, .b = 90 },
    scrollbar_thumb: ui.Color = .{ .r = 160, .g = 160, .b = 160 },
    focused_border: ui.Color = .{ .r = 96, .g = 130, .b = 200 },
    status_background: ui.Color = .{ .r = 48, .g = 48, .b = 56 },
    status_foreground: ui.Color = .{ .r = 225, .g = 225, .b = 225 },
    status_action: ui.Color = .{ .r = 120, .g = 180, .b = 255 },
    status_disabled: ui.Color = .{ .r = 225, .g = 225, .b = 225 },
};

pub const Geometry = struct {
    /// Width of the area inside the border, including the scrollbar column.
    root_width: usize,
    /// Height of the area inside the border.
    root_height: usize,
    border: usize,
    content_width: usize,
    content_rows: usize,
    visible_rows: usize,
    scroll_top: usize,
    scrollbar: bool,
    /// Mirrors user-driven wheel scrolling back to the owning widget.
    on_scroll: ?ui.ScrollCallback = null,
};

pub const HoverWidget = struct {
    containerDomNode: *ui.Node,
    contentsDomNode: *ui.Node,
    scroll_view: *ui.ScrollView,

    /// Builds the border container and its scroll view. `scroll_view` is
    /// caller-owned storage that must outlive the returned nodes.
    pub fn build(
        doc: *ui.Document,
        scroll_view: *ui.ScrollView,
        geometry: Geometry,
        theme: Theme,
    ) !HoverWidget {
        const root = try doc.createElement(.div);
        errdefer doc.destroy(root);
        try root.addClass(css.Class.monaco_hover);
        root.setStyle(.{
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(geometry.root_width) },
            .height = .{ .cells = @floatFromInt(geometry.root_height) },
            .border = .all(@floatFromInt(geometry.border)),
        });

        try scroll_view.init(doc, root, .{
            .width = geometry.root_width,
            .height = geometry.visible_rows,
            .content_width = geometry.content_width,
            .content_height = @max(geometry.content_rows, geometry.visible_rows),
            .initial_scroll = geometry.scroll_top,
            .scrollbar = geometry.scrollbar,
            // The hover root's class paints the themed background; the bar
            // column stays transparent except for the thumb.
            .background = null,
            .track_color = null,
            .thumb_color = theme.scrollbar_thumb,
            .on_scroll = geometry.on_scroll,
        });
        try scroll_view.viewport.addClass(css.Class.monaco_hover_content);

        return .{
            .containerDomNode = root,
            .contentsDomNode = scroll_view.contentNode(),
            .scroll_view = scroll_view,
        };
    }
};
