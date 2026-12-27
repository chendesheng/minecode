//! Paints the derived box tree into a cell grid.
//!
//! Each box carries its resolved `ComputedStyle`; classes are resolved from the
//! document stylesheet during box derivation. Paint properties remain
//! declarations and are inherited here, down the live box chain, so hover
//! overlays compose without re-running layout. Style-only `display: contents`
//! ancestors contribute a paint delta carried by the box.
//!
//! Borders paint as single-line box-drawing glyphs, or as cell-border protocol
//! attributes on the box edge when the terminal supports them.
//! A repeating diagonal background uses one box-drawing glyph per cell.
//! Cell proportions determine its angle and spacing.
//!
//! Replaced `img` content paints as kitty Unicode-placeholder cells (the image
//! id in the foreground color, `ui/src/terminal/image.zig`). As with WebKit
//! image drawing, only painted images request animation playback. A built-in
//! `<spinner>` paints its current single-cell activity glyph. Writing image
//! placeholder cells interns a grapheme cluster, so painting is fallible;
//! every other paint path is allocation-free.

const std = @import("std");
const box = @import("../layout/box.zig");
const cell = @import("cell.zig");
const cell_border = @import("cell_border.zig");
const dom = @import("../dom/dom.zig");
const image_mod = @import("../terminal/image.zig");
const layout = @import("../layout/layout.zig");
const style_mod = @import("../style/style.zig");
const text_render = @import("text.zig");
const terminal_width = @import("../text_width.zig");

const CellGrid = cell.CellGrid;
const LayoutBox = box.LayoutBox;
const PaintStyle = cell.PaintStyle;
const Rect = style_mod.Rect;
const Unit = style_mod.LayoutUnit;
const Style = style_mod.ComputedStyle;

/// One-shot convenience for tests: build the box tree, lay it out and paint.
pub fn paintDocument(doc: *dom.Document, grid: *CellGrid) !void {
    var tree = try box.BoxTree.init(doc.allocator);
    defer tree.deinit();
    try tree.rebuild(doc);
    try layout.layoutTree(&tree, doc);
    try paintTree(&tree, doc, grid);
}

pub fn paintTree(tree: *const box.BoxTree, doc: *const dom.Document, grid: *CellGrid) !void {
    try paintTreeWithBorderCapabilities(tree, doc, grid, .{});
    grid.text_cursor = focusedTextCursor(tree, doc, grid);
}

pub fn paintTreeWithBorderCapabilities(tree: *const box.BoxTree, doc: *const dom.Document, grid: *CellGrid, capabilities: cell_border.Capabilities) !void {
    if (doc.images.imageRuntime()) |runtime| runtime.beginPaint();
    const viewport = Rect{
        .w = Unit.fromUsize(doc.cols),
        .h = Unit.fromUsize(doc.rows),
    };
    try paintBox(doc, tree.root, grid, .{}, .visible, null, doc.hover_target != null, viewport, .{
        .cell_borders = tree.cell_borders,
        .capabilities = capabilities,
        .tree = tree,
    });
}

/// Paint a mounted element in window coordinates for hosts with native cell layers.
pub fn paintElement(tree: *const box.BoxTree, node: *dom.Node, grid: *CellGrid, capabilities: cell_border.Capabilities) !void {
    const element = tree.find(node) orelse return;
    const viewport = Rect{ .w = Unit.fromUsize(grid.cols), .h = Unit.fromUsize(grid.rows) };
    const doc = node.ownerDocument();
    const parent = ancestorPaint(tree, doc, element.parent, viewport);
    try paintBox(doc, element, grid, parent.style, parent.visibility, parent.hover_visibility, parent.in_hover_chain, parent.clip, .{
        .cell_borders = tree.cell_borders,
        .capabilities = capabilities,
        .tree = tree,
    });
}

const TextCursor = @import("../terminal/screen.zig").TextCursor;

fn cursorAtBox(doc: *const dom.Document, current: *const LayoutBox, grid: *const CellGrid, clip: Rect) ?TextCursor {
    const cursor = doc.text_cursor orelse return null;
    if (current.owner != cursor.owner) return null;
    const content = current.contentRect();
    const x = content.x.add(Unit.fromUsize(cursor.column));
    const y = content.y.add(Unit.fromUsize(cursor.row));
    const bounds = ClipBounds.init(grid, Rect.intersect(content, clip));
    if (x.raw < 0 or y.raw < 0 or !bounds.contains(x.snap(), y.snap())) return null;
    return .{ .col = x.snap(), .row = y.snap(), .shape = cursor.shape, .blinking = cursor.blinking };
}

/// Resolve the focused control's caret through the same ancestor clip as its text.
pub fn focusedTextCursor(tree: *const box.BoxTree, doc: *const dom.Document, grid: *const CellGrid) ?TextCursor {
    const cursor = doc.text_cursor orelse return null;
    if (doc.focusedElement() != cursor.owner) return null;
    const current = tree.find(cursor.owner) orelse return null;
    const viewport = Rect{ .w = Unit.fromUsize(grid.cols), .h = Unit.fromUsize(grid.rows) };
    const state = ancestorPaint(tree, doc, current, viewport);
    if (state.visibility != .visible) return null;
    return cursorAtBox(doc, current, grid, state.clip);
}

const ChildPaint = struct {
    style: PaintStyle = .{},
    visibility: style_mod.Visibility = .visible,
    hover_visibility: ?style_mod.Visibility = null,
    hover: ?style_mod.HoverStyle = null,
    in_hover_chain: bool = false,
    clip: Rect,
};

fn ancestorPaint(tree: *const box.BoxTree, doc: *const dom.Document, ancestor: ?*const LayoutBox, viewport: Rect) ChildPaint {
    const current = ancestor orelse return .{ .in_hover_chain = doc.hover_target != null, .clip = viewport };
    const parent = ancestorPaint(tree, doc, current.parent, viewport);
    return childPaint(tree, current, parent.style, parent.hover_visibility, parent.in_hover_chain, parent.clip);
}

fn childPaint(tree: *const box.BoxTree, current: *const LayoutBox, inherited: PaintStyle, hover_visibility: ?style_mod.Visibility, in_hover_chain: bool, clip: Rect) ChildPaint {
    const elem = current.asElementConst();
    const style = &elem.style;
    const kind = current.kind();
    const anonymous = kind == .anonymous_inline or
        kind == .anonymous_flex_item;
    var base = if (current.bits.has_paint_delta)
        mergeTextStyle(inherited, tree.paintDeltaFor(current))
    else
        inherited;
    if (!anonymous) base = mergeStyle(base, style);
    if (kind == .element) {
        if (current.owner) |owner| if (owner.rareData()) |rare| if (rare.decoration) |decoration| {
            if (decoration == .text_effects) {
                base.attrs = setAttr(base.attrs, cell.Attr.blink, decoration.text_effects.blink);
                base.attrs = setAttr(base.attrs, cell.Attr.overline, decoration.text_effects.overline);
            }
        };
    }
    var child_in_hover = in_hover_chain;
    var hover: ?style_mod.HoverStyle = null;
    if (in_hover_chain and kind == .element) {
        if (current.owner) |owner| {
            child_in_hover = owner.isHovered();
            if (child_in_hover and owner.bits.has_hover_style) {
                hover = owner.hoverStyle();
            }
        }
    }
    const own = if (hover) |value| mergeHoverStyle(base, value) else base;
    const child_hover_visibility = if (hover) |value| value.visibility orelse hover_visibility else hover_visibility;
    const visibility = child_hover_visibility orelse style.visibility;
    return .{
        .style = own,
        .hover = hover,
        .in_hover_chain = child_in_hover,
        .visibility = visibility,
        .hover_visibility = child_hover_visibility,
        .clip = switch (style.overflow) {
            .visible => clip,
            .hidden, .clip => Rect.intersect(clip, elem.padding_rect),
        },
    };
}

const BorderOptions = struct {
    cell_borders: bool,
    capabilities: cell_border.Capabilities,
    tree: *const box.BoxTree,
};

fn paintBox(
    doc: *const dom.Document,
    current: *const LayoutBox,
    grid: *CellGrid,
    inherited: PaintStyle,
    inherited_visibility: style_mod.Visibility,
    hover_visibility: ?style_mod.Visibility,
    in_hover_chain: bool,
    clip: Rect,
    borders: BorderOptions,
) anyerror!void {
    if (clip.isEmpty()) return;
    const ellipses: []const box.LineEllipsis = if (current.bits.has_line_ellipses)
        borders.tree.line_ellipses.get(current) orelse &.{}
    else
        &.{};
    if (ellipses.len == 0) {
        return paintBoxContent(doc, current, grid, inherited, inherited_visibility, hover_visibility, in_hover_chain, clip, borders);
    }

    // An inline run's display records affect only the overflowing lines.
    // Retain the original layout and hit boxes. Paint ordinary bands with
    // their usual clip and overflowing bands up to the marker; the inline
    // clip also suppresses the non-fitting atomic items and their backgrounds.
    var y = clip.y;
    for (ellipses) |line| {
        const bottom = line.y.add(line.height);
        if (bottom.raw <= clip.y.raw) continue;
        if (line.y.raw >= clip.bottom().raw) break;
        if (line.y.raw > y.raw) {
            const ordinary = Rect.intersect(clip, .{ .x = clip.x, .y = y, .w = clip.w, .h = line.y.sub(y) });
            try paintBoxContent(doc, current, grid, inherited, inherited_visibility, hover_visibility, in_hover_chain, ordinary, borders);
        }
        const band = Rect.intersect(clip, .{
            .x = clip.x,
            .y = line.y,
            .w = line.x.sub(clip.x).max(Unit.zero),
            .h = line.height,
        });
        try paintBoxContent(doc, current, grid, inherited, inherited_visibility, hover_visibility, in_hover_chain, band, borders);
        if (line.marker and (hover_visibility orelse inherited_visibility) == .visible) {
            // The ellipsis takes the containing block's paint style, not
            // that of whichever styled span happened to be truncated.
            const marker_clip = Rect.intersect(clip, .{ .x = line.x, .y = line.text_y, .w = Unit.one, .h = Unit.one });
            if (!marker_clip.isEmpty()) drawLayoutText(doc, grid, "…", line.x, line.text_y, inherited, true, marker_clip);
        }
        y = y.max(bottom);
    }
    if (y.raw < clip.bottom().raw) {
        const ordinary = Rect.intersect(clip, .{ .x = clip.x, .y = y, .w = clip.w, .h = clip.bottom().sub(y) });
        try paintBoxContent(doc, current, grid, inherited, inherited_visibility, hover_visibility, in_hover_chain, ordinary, borders);
    }
}

fn paintBoxContent(
    doc: *const dom.Document,
    current: *const LayoutBox,
    grid: *CellGrid,
    inherited: PaintStyle,
    /// Visibility inherited by text and anonymous runs. Element boxes resolve
    /// their own computed value; text boxes have none of their own.
    inherited_visibility: style_mod.Visibility,
    /// A hover visibility declaration from an ancestor in the hover chain.
    /// It wins over every base visibility below it (see `HoverStyle.visibility`).
    hover_visibility: ?style_mod.Visibility,
    /// False outside the active hover ancestor chain, avoiding owner/rare_data
    /// lookups for every descendant of a non-hovered branch.
    in_hover_chain: bool,
    clip: Rect,
    borders: BorderOptions,
) !void {
    if (clip.isEmpty()) return;

    switch (current.kind()) {
        .text => {
            if ((hover_visibility orelse inherited_visibility) == .hidden) return;
            const text_box = current.asTextConst();
            var own = if (current.bits.has_paint_delta)
                mergeTextStyle(inherited, borders.tree.paintDeltaFor(current))
            else
                inherited;
            var keep_background = true;
            if (text_box.paint_ref) |paint| {
                if (hasPaintDelta(paint)) own = mergeTextStyle(own, paint.*);
                // Backgrounds are not inherited in CSS. A text run with no
                // background of its own sits on whatever the cell already shows;
                // this is what lets a transparent label over a filled panel keep
                // the panel color instead of punching a hole with the root's.
                keep_background = paint.background == null;
            }
            if (!current.bits.has_text_layout) {
                drawSelectableText(doc, current, grid, .{ .text = text_box.text, .x = current.rect.x, .y = current.rect.y }, own, keep_background, clip, true);
            } else {
                for (text_box.text_fragments) |fragment| {
                    drawSelectableText(doc, current, grid, fragment, own, keep_background, clip, true);
                }
            }
        },
        .initial_containing_block, .element, .anonymous_inline, .anonymous_flex_item => {
            const elem = current.asElementConst();
            const style = &elem.style;
            if (style.display == .none or style.display == .contents) return;

            const rect = current.rect;
            // Early clip culling: use lazy subtree bounds when available,
            // otherwise cull clipping boxes whose border rect misses `clip`.
            if (borders.tree.overflow_bounds_valid) {
                if (Rect.intersect(borders.tree.subtreeRect(current), clip).isEmpty()) return;
            } else if (style.overflow != .visible and elem.inline_fragments.len == 0 and !current.isReplaced() and Rect.intersect(rect, clip).isEmpty()) {
                return;
            }

            const state = childPaint(borders.tree, current, inherited, hover_visibility, in_hover_chain, clip);
            const own = state.style;
            const hover = state.hover;
            const visibility = state.visibility;
            const visible = visibility == .visible;
            // A hidden box keeps its layout and hit box but paints only its
            // descendants that override visibility back to visible.
            if (visible) {
                const paints_background = style.background != null or (style.reverse() orelse false) or
                    (hover != null and (hover.?.background != null or (hover.?.reverse orelse false)));
                const has_border = style.border_style != .none and (if (borders.cell_borders)
                    current.bits.has_cell_border
                else
                    (style.border.left.raw > 0 or style.border.right.raw > 0 or style.border.top.raw > 0 or style.border.bottom.raw > 0));
                if (elem.inline_fragments.len > 0) {
                    const border = if (has_border) style_mod.borderWidthsPtr(style) else style_mod.Edges{};
                    const cell_border_edges = if (has_border and borders.cell_borders) borders.tree.cellBorderFor(current) else style_mod.Edges{};
                    const border_color = if (has_border) (if (hover) |value|
                        value.border_color orelse style.border_color
                    else
                        style.border_color) else null;
                    for (elem.inline_fragments) |fragment| {
                        const fragment_rect = Rect{
                            .x = fragment.x,
                            .y = fragment.y,
                            .w = fragment.w,
                            .h = fragment.h,
                        };
                        if (paints_background) {
                            const fill = Rect.intersect(fragment_rect, clip);
                            grid.fillLayoutRect(fill, own);
                        }
                        if (style.backgroundPattern() == .diagonal) drawDiagonalFill(grid, Rect.intersect(fragment_rect, clip), own);
                        if (has_border) {
                            if (borders.cell_borders) {
                                drawCellBorder(grid, fragment_rect, cell_border_edges, style.border_style, border_color, own, clip);
                            } else {
                                drawBorder(grid, fragment_rect, border, border_color, own, clip, style.border_style == .rounded);
                            }
                        }
                    }
                } else if (has_border) {
                    const border = style_mod.borderWidthsPtr(style);
                    const cell_border_edges = if (borders.cell_borders) borders.tree.cellBorderFor(current) else style_mod.Edges{};
                    const border_color = if (hover) |value|
                        value.border_color orelse style.border_color
                    else
                        style.border_color;
                    const round = style.border_style == .rounded;
                    // In cell-border mode the style border is zeroed during box
                    // derivation; the protocol edges live on `cell_border`, and
                    // a rounded box still uses the native rounded frame.
                    const frame_border = if (borders.cell_borders) cell_border_edges else border;
                    const want_rounded_frame = round and borders.capabilities.has(.round) and
                        frame_border.left.raw > 0 and frame_border.right.raw > 0 and
                        frame_border.top.raw > 0 and frame_border.bottom.raw > 0;
                    const fill = if (paints_background or want_rounded_frame) Rect.intersect(rect, clip) else Rect{};
                    const rounded_frame = if (want_rounded_frame and std.meta.eql(fill, rect))
                        cell.RoundedCellFrame.capture(grid, rect)
                    else
                        null;
                    if (paints_background) {
                        grid.fillLayoutRect(fill, own);
                    }
                    if (style.backgroundPattern() == .diagonal) drawDiagonalFill(grid, Rect.intersect(rect, clip), own);
                    if (rounded_frame) |frame| {
                        if (paints_background) grid.clearLayoutBordersRect(rect);
                        const stroke = cellBorderStroke(frame_border.top, border_color, own);
                        frame.paint(grid, borders.capabilities, stroke.color);
                    } else if (borders.cell_borders) {
                        drawCellBorder(grid, rect, cell_border_edges, style.border_style, border_color, own, clip);
                    } else {
                        drawBorder(grid, rect, border, border_color, own, clip, round);
                    }
                } else {
                    if (paints_background) {
                        grid.fillLayoutRect(Rect.intersect(rect, clip), own);
                    }
                    if (style.backgroundPattern() == .diagonal) drawDiagonalFill(grid, Rect.intersect(rect, clip), own);
                }
            }

            if (visible and current.kind() == .element) {
                if (current.owner) |owner| if (owner.rareData()) |rare| if (rare.decoration) |decoration|
                    decoration.paint(grid, rect, clip, borders.cell_borders, borders.capabilities);
            }
            const child_clip = state.clip;

            // Table rules, horizontal rules and disclosure markers belong to
            // the element's box, outside its selectable text children.
            if (visible and !child_clip.isEmpty()) {
                if (current.owner) |owner| if (owner.isTag(.hr) and elem.content_rect.w.raw > 0) {
                    const signed_row = elem.content_rect.y.round();
                    if (signed_row >= 0 and signed_row < grid.rows) {
                        var decoration = own;
                        if (style.border_color) |color| decoration.fg = cell.packColor(color);
                        const bounds = ClipBounds.init(grid, child_clip);
                        const x0: i64 = elem.content_rect.x.round();
                        const x1: i64 = x0 + @as(i64, @intCast(elem.content_rect.w.snap()));
                        if (x1 > 0) {
                            fillBorderRun(grid, bounds, @intCast(signed_row), @intCast(@max(x0, 0)), @intCast(x1), '─', decoration);
                        }
                    }
                };
                if (current.bits.has_decoration_fragments) {
                    var decoration = own;
                    if (style.border_color) |color| decoration.fg = cell.packColor(color);
                    for (borders.tree.decorationFragmentsFor(current)) |fragment| drawSelectableText(doc, current, grid, fragment, decoration, true, child_clip, !tableRuleOwner(current.owner));
                }
            }

            if (visible and current.bits.has_list_marker and !child_clip.isEmpty()) if (borders.tree.list_markers.get(current)) |marker| {
                drawSelectableText(doc, current, grid, .{
                    .text = marker.text,
                    .x = elem.content_rect.x.sub(marker.width),
                    .y = elem.content_rect.y.add(marker.line_offset),
                    .width = marker.width,
                }, own, true, child_clip, true);
            };

            // A spinner is a void replaced box painting its current frame
            // glyph. Inherited paint attributes, clipping and visibility are
            // already resolved; no children are traversed.
            if (current.owner) |owner| if (owner.isSpinner()) {
                if (visible and !child_clip.isEmpty()) {
                    drawLayoutText(doc, grid, owner.spinnerGlyph(), elem.content_rect.x, elem.content_rect.y, own, true, child_clip);
                }
                return;
            };

            // A replaced box paints its image content instead of children.
            // Source-loaded images upload lazily here and declare the terminal
            // placement for the box's rendered cell grid, the way a browser
            // resolves the image resource before drawing it.
            if (current.bits.has_image) if (borders.tree.imageFor(current)) |box_img| {
                const image = box_img.image;
                if (visible) {
                    if (box_img.entry) |entry| {
                        const image_id = try doc.images.ensureUploaded(entry);
                        if (image_id != 0) {
                            try doc.images.ensurePlaced(
                                entry,
                                elem.content_rect.w.snap(),
                                elem.content_rect.h.snap(),
                            );
                            try paintImage(doc.images.imageRuntime(), grid, elem.content_rect, .{
                                .image_id = image_id,
                                .width = image.width,
                                .height = image.height,
                            }, own, clip);
                        }
                    } else {
                        try paintImage(doc.images.imageRuntime(), grid, elem.content_rect, image, own, clip);
                    }
                }
                return;
            };

            if (!child_clip.isEmpty()) {
                if (borders.tree.paintOrderOverride(current)) |ordered| {
                    for (ordered) |child| {
                        try paintBox(doc, child, grid, own, visibility, state.hover_visibility, state.in_hover_chain, child_clip, borders);
                    }
                } else {
                    var child = elem.first_child;
                    while (child) |c| : (child = c.next) {
                        try paintBox(doc, c, grid, own, visibility, state.hover_visibility, state.in_hover_chain, child_clip, borders);
                    }
                }
            }
        },
    }
}

/// Paints a replaced image as kitty Unicode-placeholder cells. Each cell keeps
/// the normal cluster and colors, and its foreground color carries the image
/// id; the terminal resolves it against the virtual placement the host
/// published for the image. Cells are clipped like text, but the row/column
/// diacritic indices stay relative to the whole image, so a partially scrolled
/// image addresses the visible part instead of restarting at its origin.
fn paintImage(
    runtime: ?*image_mod.Runtime,
    grid: *CellGrid,
    rect: Rect,
    image: dom.Image,
    paint: PaintStyle,
    clip: Rect,
) !void {
    if (rect.isEmpty()) return;

    const origin_x: i64 = rect.x.floor();
    const origin_y: i64 = rect.y.floor();
    const width: i64 = rect.w.round();
    const height: i64 = rect.h.round();
    // The diacritic table addresses this many rows/columns; cells past it
    // would repeat the last mark, so they are left empty instead.
    const max_cells: i64 = @intCast(image_mod.max_grid_index + 1);

    const clip_left: i64 = @intCast(clip.x.snap());
    const clip_top: i64 = @intCast(clip.y.snap());
    const clip_right: i64 = @intCast(@min(grid.cols, clip.right().snap()));
    const clip_bottom: i64 = @intCast(@min(grid.rows, clip.bottom().snap()));

    const first_col = @max(clip_left, @max(origin_x, 0));
    const last_col = @min(clip_right, origin_x + @min(width, max_cells));
    const first_row = @max(clip_top, @max(origin_y, 0));
    const last_row = @min(clip_bottom, origin_y + @min(height, max_cells));
    if (first_col >= last_col or first_row >= last_row) return;
    if (runtime) |images| images.paintedImage(image.image_id);

    var row = first_row;
    while (row < last_row) : (row += 1) {
        const image_row: usize = @intCast(row - origin_y);
        var col = first_col;
        while (col < last_col) : (col += 1) {
            const image_col: usize = @intCast(col - origin_x);
            try image_mod.putPlaceholderWithBackground(
                grid,
                @intCast(col),
                @intCast(row),
                image.image_id,
                image_row,
                image_col,
                paint.bg,
            );
        }
    }
}

fn hasPaintDelta(paint: *const style_mod.PaintStyle) bool {
    return paint.color != null or paint.background != null or paint.underline_color != null or
        paint.bold != null or paint.italic != null or paint.underline != null or
        paint.strikethrough != null or paint.dim != null or paint.reverse != null;
}

fn mergeTextStyle(base: PaintStyle, paint: style_mod.PaintStyle) PaintStyle {
    var result = base;
    if (paint.color) |color| result.fg = cell.packColor(color);
    if (paint.background) |color| result.bg = cell.packColor(color);
    if (paint.underline_color) |color| result.underline_fg = cell.packColor(color);
    if (paint.bold) |on| result.attrs = setAttr(result.attrs, cell.Attr.bold, on);
    if (paint.italic) |on| result.attrs = setAttr(result.attrs, cell.Attr.italic, on);
    if (paint.underline) |on| {
        if (on) {
            applyUnderline(&result, paint.underline_style);
        } else {
            result.attrs &= ~(cell.Attr.underline | cell.Attr.underline_style_mask);
            result.underline_fg = 0;
        }
    }
    if (paint.strikethrough) |on| result.attrs = setAttr(result.attrs, cell.Attr.strikethrough, on);
    if (paint.dim) |on| result.attrs = setAttr(result.attrs, cell.Attr.dim, on);
    if (paint.reverse) |on| result.attrs = setAttr(result.attrs, cell.Attr.inverse, on);
    return result;
}

fn mergeStyle(base: PaintStyle, style: *const Style) PaintStyle {
    var result = base;
    if (style.color) |color| result.fg = cell.packColor(color);
    if (style.background) |color| result.bg = cell.packColor(color);
    if (!style.paint_flags.isEmpty()) {
        if (style.bold()) |on| result.attrs = setAttr(result.attrs, cell.Attr.bold, on);
        if (style.italic()) |on| result.attrs = setAttr(result.attrs, cell.Attr.italic, on);
        if (style.underline()) |on| {
            if (on) {
                applyUnderline(&result, style.underlineStyle() orelse .single);
            } else {
                result.attrs &= ~(cell.Attr.underline | cell.Attr.underline_style_mask);
                result.underline_fg = 0;
            }
        } else if (style.underlineStyle()) |underline_style| {
            if ((result.attrs & cell.Attr.underline) != 0) applyUnderline(&result, underline_style);
        }
        if (style.strikethrough()) |on| result.attrs = setAttr(result.attrs, cell.Attr.strikethrough, on);
        if (style.isDim()) |on| result.attrs = setAttr(result.attrs, cell.Attr.dim, on);
        if (style.reverse()) |on| result.attrs = setAttr(result.attrs, cell.Attr.inverse, on);
    }
    return result;
}

/// Overlays a hover declaration on the element's merged paint. Colors replace;
/// boolean attributes are set or cleared according to the optional field, so a
/// hover rule can remove a base attribute.
fn mergeHoverStyle(base: PaintStyle, hover: style_mod.HoverStyle) PaintStyle {
    var result = base;
    if (hover.color) |color| result.fg = cell.packColor(color);
    if (hover.background) |color| result.bg = cell.packColor(color);
    if (hover.bold) |on| result.attrs = setAttr(result.attrs, cell.Attr.bold, on);
    if (hover.italic) |on| result.attrs = setAttr(result.attrs, cell.Attr.italic, on);
    if (hover.underline) |on| {
        if (on) {
            applyUnderline(&result, hover.underline_style);
        } else {
            result.attrs &= ~(cell.Attr.underline | cell.Attr.underline_style_mask);
            result.underline_fg = 0;
        }
    }
    if (hover.strikethrough) |on| result.attrs = setAttr(result.attrs, cell.Attr.strikethrough, on);
    if (hover.dim) |on| result.attrs = setAttr(result.attrs, cell.Attr.dim, on);
    if (hover.reverse) |on| result.attrs = setAttr(result.attrs, cell.Attr.inverse, on);
    return result;
}

fn setAttr(attrs: u16, bit: u16, on: bool) u16 {
    return if (on) attrs | bit else attrs & ~bit;
}

fn applyUnderline(result: *PaintStyle, underline_style: style_mod.UnderlineStyle) void {
    result.attrs &= ~cell.Attr.underline_style_mask;
    result.attrs |= cell.underlineAttr(underline_style);
}

/// The clip rectangle snapped and clamped once per border pass, so per-cell
/// border writers do not re-run `snap` for every cell.
const ClipBounds = struct {
    left: usize,
    top: usize,
    right: usize,
    bottom: usize,

    fn init(grid: *const CellGrid, clip: Rect) ClipBounds {
        return .{
            .left = clip.x.snap(),
            .top = clip.y.snap(),
            // Out-of-grid cells are dropped by the cell writers either way, so
            // clamping here is behavior preserving and keeps every span index
            // inside its planes.
            .right = @min(grid.cols, clip.right().snap()),
            .bottom = @min(grid.rows, clip.bottom().snap()),
        };
    }

    fn contains(self: ClipBounds, col: usize, row: usize) bool {
        return col >= self.left and col < self.right and
            row >= self.top and row < self.bottom;
    }
};

/// Paint over the existing background before borders and child content.
fn drawDiagonalFill(grid: *CellGrid, rect: Rect, paint: PaintStyle) void {
    const bounds = ClipBounds.init(grid, rect);
    if (bounds.left >= bounds.right or bounds.top >= bounds.bottom) return;
    for (bounds.top..bounds.bottom) |row| {
        grid.fillGlyphSpan(grid.index(bounds.left, row), bounds.right - bounds.left, '╱', 1, paint, true);
    }
}

fn drawBorder(
    grid: *CellGrid,
    rect: Rect,
    border: style_mod.Edges,
    border_color: ?style_mod.Color,
    inherited: PaintStyle,
    clip: Rect,
    round: bool,
) void {
    if (border.left.raw <= 0 and border.right.raw <= 0 and border.top.raw <= 0 and border.bottom.raw <= 0) return;

    const x0 = rect.x.snap();
    const y0 = rect.y.snap();
    const x1 = rect.right().snap();
    const y1 = rect.bottom().snap();
    if (x1 <= x0 or y1 <= y0) return;

    const left = @min(border.left.snap(), x1 - x0);
    const right = @min(border.right.snap(), x1 - x0 - left);
    const top = @min(border.top.snap(), y1 - y0);
    const bottom = @min(border.bottom.snap(), y1 - y0 - top);

    var paint = PaintStyle{ .fg = inherited.fg, .bg = inherited.bg, .underline_fg = inherited.underline_fg, .attrs = 0 };
    if (border_color) |color| paint.fg = cell.packColor(color);

    const bounds = ClipBounds.init(grid, clip);

    var row = y0;
    while (row < y0 + top) : (row += 1) {
        borderRow(grid, bounds, row, x0, x1, left, right, if (round) '╭' else '┌', if (round) '╮' else '┐', paint);
    }

    row = y1 - bottom;
    while (row < y1) : (row += 1) {
        borderRow(grid, bounds, row, x0, x1, left, right, if (round) '╰' else '└', if (round) '╯' else '┘', paint);
    }

    row = y0 + top;
    while (row < y1 - bottom) : (row += 1) {
        fillBorderRun(grid, bounds, row, x0, x0 + left, '│', paint);
        fillBorderRun(grid, bounds, row, x1 - right, x1, '│', paint);
    }
}

/// One horizontal border row: the two corner runs and the dash run. Each run is
/// clipped and written as one span instead of one bounds-checked glyph per cell.
fn borderRow(
    grid: *CellGrid,
    bounds: ClipBounds,
    row: usize,
    x0: usize,
    x1: usize,
    left: usize,
    right: usize,
    left_glyph: u21,
    right_glyph: u21,
    paint: PaintStyle,
) void {
    fillBorderRun(grid, bounds, row, x0, x0 + left, left_glyph, paint);
    fillBorderRun(grid, bounds, row, x0 + left, x1 - right, '─', paint);
    fillBorderRun(grid, bounds, row, x1 - right, x1, right_glyph, paint);
}

/// Fills the horizontal span `[start, end)` on `row`, clipped to the snapped
/// bounds. The background underneath the border is preserved per cell.
fn fillBorderRun(
    grid: *CellGrid,
    bounds: ClipBounds,
    row: usize,
    start: usize,
    end: usize,
    glyph: u21,
    paint: PaintStyle,
) void {
    if (row < bounds.top or row >= bounds.bottom) return;
    const left = @max(start, bounds.left);
    const right = @min(end, bounds.right);
    if (left >= right) return;
    grid.fillGlyphSpan(row * grid.cols + left, right - left, glyph, 1, paint, true);
}

/// Cell-border mode: paint the border as terminal cell attributes on the box's
/// outer edges instead of box-drawing glyphs. Nothing is written to the glyph
/// plane, so the border shares its cells with text and costs no layout space.
/// The placement is centred, which lets two adjacent boxes merge a shared edge
/// in the terminal.
fn drawCellBorder(
    grid: *CellGrid,
    rect: Rect,
    border: style_mod.Edges,
    border_style: style_mod.BorderStyle,
    border_color: ?style_mod.Color,
    inherited: PaintStyle,
    clip: Rect,
) void {
    if (border_style == .none) return;
    if (border.left.raw <= 0 and border.right.raw <= 0 and border.top.raw <= 0 and border.bottom.raw <= 0) return;

    const x0 = rect.x.snap();
    const y0 = rect.y.snap();
    const x1 = rect.right().snap();
    const y1 = rect.bottom().snap();
    if (x1 <= x0 or y1 <= y0) return;

    const bounds = ClipBounds.init(grid, clip);
    const first_col = @max(x0, bounds.left);
    const last_col = @min(x1, bounds.right);
    const first_row = @max(y0, bounds.top);
    const last_row = @min(y1, bounds.bottom);

    if (border.top.raw > 0 and y0 >= bounds.top and y0 < bounds.bottom) {
        const stroke = cellBorderStroke(border.top, border_color, inherited);
        grid.addBorderHorizontalSpan(y0, first_col, last_col, cell_border.Segment.top, stroke);
    }
    if (border.bottom.raw > 0 and y1 - 1 >= bounds.top and y1 - 1 < bounds.bottom) {
        const stroke = cellBorderStroke(border.bottom, border_color, inherited);
        grid.addBorderHorizontalSpan(y1 - 1, first_col, last_col, cell_border.Segment.bottom, stroke);
    }
    if (border.left.raw > 0 and x0 >= bounds.left and x0 < bounds.right) {
        const stroke = cellBorderStroke(border.left, border_color, inherited);
        grid.addBorderVerticalSpan(x0, first_row, last_row, cell_border.Segment.left, stroke);
    }
    if (border.right.raw > 0 and x1 - 1 >= bounds.left and x1 - 1 < bounds.right) {
        const stroke = cellBorderStroke(border.right, border_color, inherited);
        grid.addBorderVerticalSpan(x1 - 1, first_row, last_row, cell_border.Segment.right, stroke);
    }
}

fn cellBorderStroke(
    width_cells: Unit,
    border_color: ?style_mod.Color,
    inherited: PaintStyle,
) cell_border.Stroke {
    // One cell of CSS border maps to the protocol demo's 16/256-cell stroke;
    // a 4-cell border reaches the protocol's 1/4-cell width cap.
    const units = (@as(i64, width_cells.raw) + 2) >> 2;
    const width: u8 = @intCast(std.math.clamp(units, 1, 64));
    const color: cell_border.ColorValue = if (border_color) |value|
        .{ .rgb = value }
    else if (inherited.fg != 0)
        .{ .rgb = cell.unpackColor(inherited.fg) }
    else
        .default_fg;
    return .{
        .width = width,
        .color = color,
        .placement = .centered,
        .layer = .below_text,
    };
}

/// A border belongs to its box, not to the root: if the box has no background
/// fill, the border sits on the cell underneath it. The box's own fill, when
/// present, has already written the cells, so preserving is correct either way.
fn keepBackground(grid: *const CellGrid, col: usize, row: usize, paint: PaintStyle) PaintStyle {
    if (col >= grid.cols or row >= grid.rows) return paint;
    var result = paint;
    result.bg = grid.bg[grid.index(col, row)];
    return result;
}

/// Cluster-aware counterpart of the loop in `drawText` for the default terminal
/// measure. Both the ASCII fast path and the streaming UAX #29 grapheme
/// iterator in `text_width` are allocation-free, so wide CJK glyphs and
/// multi-scalar emoji occupy the cells the terminal draws.
fn drawTextUnicode(
    doc: *const dom.Document,
    grid: *CellGrid,
    text: []const u8,
    start_column: i64,
    row: usize,
    row_base: usize,
    paint: PaintStyle,
    keep_background: bool,
    clip_left_usize: usize,
    clip_right_usize: usize,
) void {
    const clip_left: i64 = @intCast(clip_left_usize);
    const clip_right: i64 = @intCast(clip_right_usize);
    var iterator = terminal_width.iterator(text);
    defer iterator.deinit();

    var column = start_column;
    while (true) {
        const run = iterator.takeAsciiRun();
        if (run.len > 0) {
            if (column >= clip_right) break;
            const run_end = column + @as(i64, @intCast(run.len));
            const write_start = @max(column, clip_left);
            const write_end = @min(run_end, clip_right);
            if (write_start < write_end) {
                const skip: usize = @intCast(write_start - column);
                const length: usize = @intCast(write_end - write_start);
                grid.putAsciiSpan(row_base + @as(usize, @intCast(write_start)), run[skip .. skip + length], paint, keep_background);
            }
            column = run_end;
            continue;
        }
        const cluster = iterator.next() orelse break;
        const bytes = cluster.bytes;
        if (bytes.len == 1 and bytes[0] == '\t') {
            const tab_size: i64 = @intCast(@max(doc.tab_size, 1));
            const next: i64 = if (column < 0)
                @divFloor(column, tab_size) * tab_size + tab_size
            else
                @intCast(dom.nextTabStop(@intCast(column), doc.tab_size));
            const write_start = @max(column, clip_left);
            const write_end = @min(next, clip_right);
            if (write_start < write_end) {
                grid.fillGlyphSpan(
                    row_base + @as(usize, @intCast(write_start)),
                    @intCast(write_end - write_start),
                    ' ',
                    1,
                    paint,
                    keep_background,
                );
            }
            column = next;
            continue;
        }
        if (bytes.len == 1 and (bytes[0] < 0x20 or bytes[0] == 0x7f)) continue;

        const width: i64 = cluster.columns;
        if (width == 0) {
            // A base-less combining cluster joins the glyph drawn before it,
            // including a glyph from an earlier text fragment.
            if (column > 0 and column >= clip_left and column <= clip_right) {
                const base_col: usize = @intCast(column - 1);
                const mark_paint = if (keep_background) keepBackground(grid, base_col, row, paint) else paint;
                text_render.appendCluster(grid, @intCast(column), row, bytes, mark_paint);
            }
            continue;
        }
        if (column >= clip_right) break;
        if (column + width > clip_right) break;
        if (column >= clip_left) {
            const cell_paint = if (keep_background) keepBackground(grid, @intCast(column), row, paint) else paint;
            text_render.drawCluster(grid, @intCast(column), row, bytes, @intCast(width), cell_paint);
        }
        column += width;
    }
}

fn layoutRectForOwner(current: *const LayoutBox, node: *const dom.Node) Rect {
    var ancestor = current.parent;
    while (ancestor) |layout_box| : (ancestor = layout_box.parent) {
        if (layout_box.owner == node) return layout_box.rect;
    }
    return node.boundingRect();
}

// Selection replaces only text paint in the marked row; later overlays and
// neighboring controls keep their normal paint order.
/// Table rules and horizontal rules are generated box decorations, never
/// selectable DOM text; other generated decorations (quotes, disclosure
/// markers) remain part of their row.
fn tableRuleOwner(owner: ?*dom.Node) bool {
    const node = owner orelse return false;
    if (node.isTag(.table) or node.isTag(.hr)) return true;
    return node.isTag(.tr) and node.tableRow() != null;
}

fn drawSelectableText(doc: *const dom.Document, current: *const LayoutBox, grid: *CellGrid, fragment: box.TextFragment, paint: PaintStyle, keep_background: bool, clip: Rect, allow_selection: bool) void {
    drawLayoutText(doc, grid, fragment.text, fragment.x, fragment.y, paint, keep_background, clip);
    if (!allow_selection or doc.selected_text_rows == 0) return;
    var owner = current.owner;
    const selectable = if (owner) |node| node.computedUserSelect() != .none else false;
    while (owner) |node| : (owner = node.parent) {
        const rare = node.rareData() orelse continue;
        if (node.isSelectableTextRow() and !selectable) return;
        if ((selectable and rare.text_selection != null) or rare.text_flash != null) {
            const rect = layoutRectForOwner(current, node);
            const inline_flow = if (rare.selectable_text_row) |info| info.inline_flow else false;
            const origin = if (inline_flow) fragment.x.sub(fragment.text_column) else rect.x;
            if (selectable) if (rare.text_selection) |selection| drawTextOverlay(doc, grid, fragment, paint, rect, origin, clip, selection, false);
            if (rare.text_flash) |flash| drawTextOverlay(doc, grid, fragment, paint, rect, origin, clip, flash, true);
            return;
        }
        if (node.isSelectableTextRow()) return;
    }
}

fn drawTextOverlay(doc: *const dom.Document, grid: *CellGrid, fragment: box.TextFragment, paint: PaintStyle, rect: Rect, origin: Unit, clip: Rect, overlay: @import("../dom/selection.zig").Paint, flash: bool) void {
    const left = rect.x.max(origin.add(Unit.fromUsize(overlay.range.start)));
    const right = rect.right().min(origin.add(Unit.fromUsize(overlay.range.end)));
    if (right.raw <= left.raw) return;
    const selected_clip = Rect.intersect(clip, .{ .x = left, .y = rect.y, .w = right.sub(left), .h = rect.h });
    var selected = paint;
    selected.bg = cell.packColor(overlay.background);
    if (overlay.foreground) |fg| selected.fg = cell.packColor(fg);
    if (flash) selected.attrs = setAttr(selected.attrs, cell.Attr.inverse, false);
    drawLayoutText(doc, grid, fragment.text, fragment.x, fragment.y, selected, false, selected_clip);
}

pub fn drawText(
    doc: *const dom.Document,
    grid: *CellGrid,
    text: []const u8,
    x: f64,
    y: f64,
    paint: PaintStyle,
    keep_background: bool,
    clip: style_mod.Rect,
) void {
    drawLayoutText(doc, grid, text, Unit.fromFloat(x), Unit.fromFloat(y), paint, keep_background, clip);
}

fn drawLayoutText(
    doc: *const dom.Document,
    grid: *CellGrid,
    text: []const u8,
    x: Unit,
    y: Unit,
    paint: PaintStyle,
    keep_background: bool,
    clip: Rect,
) void {
    if (text.len == 0) return;
    // Scrolling can place text above the grid. snap() would clamp every
    // negative row to zero, overwriting the first visible line.
    const signed_row = y.round();
    if (signed_row < 0 or signed_row >= grid.rows) return;
    const row: usize = @intCast(signed_row);
    const clip_top = clip.y.snap();
    const clip_bottom = @min(grid.rows, clip.bottom().snap());
    if (row < clip_top or row >= clip_bottom) return;

    const clip_left = clip.x.snap();
    const clip_right = @min(grid.cols, clip.right().snap());
    if (clip_left >= clip_right) return;

    // Scrolled content can sit at negative x (the scroll viewport clips it).
    // Keep column signed until the clip test so the skipped glyphs keep their
    // measured width instead of collapsing to column zero.
    const row_base = row * grid.cols;
    var column: i64 = x.round();
    if (doc.measure_width == dom.defaultMeasureWidth and terminal_width.hasNonAscii(text)) {
        drawTextUnicode(doc, grid, text, column, row, row_base, paint, keep_background, clip_left, clip_right);
        return;
    }
    var offset: usize = 0;
    while (offset < text.len) {
        // Fast path for printable ASCII, which is the overwhelming case for
        // terminal editor text. Group the whole run, clip it once and write it
        // through a precomputed row base instead of decoding, measuring and
        // bounds-checking every byte.
        const byte = text[offset];
        if (byte >= 0x20 and byte < 0x7f) {
            const run_start = offset;
            while (offset < text.len and text[offset] >= 0x20 and text[offset] < 0x7f) offset += 1;
            if (column >= @as(i64, @intCast(clip_right))) break;
            const run_end = column + @as(i64, @intCast(offset - run_start));
            const write_start = @max(column, @as(i64, @intCast(clip_left)));
            const write_end = @min(run_end, @as(i64, @intCast(clip_right)));
            if (write_start < write_end) {
                const skip: usize = @intCast(write_start - column);
                const length: usize = @intCast(write_end - write_start);
                grid.putAsciiSpan(
                    row_base + @as(usize, @intCast(write_start)),
                    text[run_start + skip .. run_start + skip + length],
                    paint,
                    keep_background,
                );
            }
            column = run_end;
            continue;
        }
        const decoded = dom.decodeAt(text, offset);
        if (decoded.len == 0) break;
        offset += decoded.len;

        if (decoded.cp == '\t') {
            const tab_size: i64 = @intCast(@max(doc.tab_size, 1));
            const next: i64 = if (column < 0)
                @divFloor(column, tab_size) * tab_size + tab_size
            else
                @intCast(dom.nextTabStop(@intCast(column), doc.tab_size));
            const write_start = @max(column, @as(i64, @intCast(clip_left)));
            const write_end = @min(next, @as(i64, @intCast(clip_right)));
            if (write_start < write_end) {
                grid.fillGlyphSpan(
                    row_base + @as(usize, @intCast(write_start)),
                    @intCast(write_end - write_start),
                    ' ',
                    1,
                    paint,
                    keep_background,
                );
            }
            column = next;
            continue;
        }
        if (decoded.cp < 0x20 or decoded.cp == 0x7f) continue;

        const width: i64 = doc.measure_width(decoded.cp);
        if (width == 0) continue;
        if (column >= @as(i64, @intCast(clip_right))) break;
        if (column + width > @as(i64, @intCast(clip_right))) break;
        if (column >= @as(i64, @intCast(clip_left))) {
            const cell_paint = if (keep_background) keepBackground(grid, @intCast(column), row, paint) else paint;
            const index = row_base + @as(usize, @intCast(column));
            grid.putCellAt(index, decoded.cp, @intCast(width), cell_paint);
        }
        column += width;
    }
}
