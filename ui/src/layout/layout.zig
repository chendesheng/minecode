//! Whole-cell layout over the derived box tree.
//!
//! The solver never touches DOM geometry. LayoutBox owns all geometry.
//!
//! Supported box model: content box (`width`/`height`, bounded by
//! `min_width`/`max_width`), padding, border and margin, with absolute
//! `left`/`top` anchoring the margin box, block flow, inline text flow, and
//! flex formatting contexts. The flex pass follows css-flexbox-1 §9 and
//! TermDOM's `layoutsolver` shape (direction, wrap, grow/shrink/basis,
//! justify/align, gap, order and auto margins); it is a reimplementation in Zig
//! over this library's box tree.
//!
//! Inline text flow lives in `text_layout.zig`: UAX #14 line breaking, the
//! `white-space` family, `word-break`/`overflow-wrap`, line alignment and
//! fragments. This file only collects leaves and places atomic inline boxes.
//!
//! Replaced `img` boxes size `width`/`height: auto` from their intrinsic cell
//! size, scale the auto axis by the intrinsic ratio when the other axis is
//! definite, and participate in inline flow as one atomic item whose baseline
//! is its bottom edge. Their content, like a browser's replaced element, does
//! not break across lines.
//!
//! There is no `min-height`/`max-height`, grid, table boxes or incremental box
//! reuse yet. Flex items shrink to a zero content size rather than to an
//! automatic min-content floor. `position: fixed` still resolves like
//! `absolute`, as it did before flex was added.

const std = @import("std");
const box = @import("box.zig");
const table = @import("table.zig");
const dom = @import("../dom/dom.zig");
const image_mod = @import("../terminal/image.zig");
const linebreak = @import("linebreak.zig");
const style_mod = @import("../style/style.zig");
const text_layout = @import("text_layout.zig");

pub const Rect = style_mod.Rect;
const Unit = style_mod.LayoutUnit;

pub const Style = style_mod.ComputedStyle;
pub const Dimension = style_mod.Dimension;
const ComputedDimension = style_mod.ComputedDimension;
pub const Edges = style_mod.Edges;
pub const LayoutBox = box.LayoutBox;
pub const BoxTree = box.BoxTree;

/// The solver only allocates temporary flex lists.
const LayoutError = error{OutOfMemory};

/// Convenience for one-shot measurements. The caller owns the returned tree
/// and must deinitialize it before the document.
pub fn layoutDocument(doc: *dom.Document) !BoxTree {
    var tree = try BoxTree.init(doc.allocator);
    errdefer tree.deinit();
    try tree.rebuild(doc);
    try layoutTree(&tree, doc);
    return tree;
}

pub fn layoutTree(tree: *BoxTree, doc: *dom.Document) LayoutError!void {
    const scratch_retain_limit = @min(tree.layout_scratch_limit, 4 * 1024 * 1024);
    tree.line_ellipses = .empty;
    _ = tree.scratch.reset(if (tree.scratch.queryCapacity() > scratch_retain_limit) .free_all else .retain_capacity);
    tree.syncIntrinsicSettings(doc);
    var ctx = LayoutContext{
        .doc = doc,
        .allocator = tree.scratch.allocator(),
        .line_ellipses = &tree.line_ellipses,
        .list_markers = &tree.list_markers,
        .tables = try linebreak.LineBreakTables.init(tree.scratch.allocator()),
        .intrinsic_epoch = tree.intrinsic_epoch,
    };
    defer ctx.tables.deinit();

    const viewport = Rect{
        .w = Unit.fromUsize(doc.cols),
        .h = Unit.fromUsize(doc.rows),
    };
    tree.root.rect = viewport;
    tree.root.padding_rect = viewport;
    tree.root.content_rect = viewport;
    _ = try layoutBlockChildren(&ctx, tree.root, viewport, null);
    try layoutOutOfFlow(&ctx, tree.root, viewport);
    clearNeedsLayoutSubtree(tree.root);
    tree.clearNeedsLayout();
}

/// Solves one already-built out-of-flow box subtree (a retained editor line,
/// gutter row or part) without resetting the layout scratch, so fragments for
/// clean boxes stay valid. Used by the retained editor view.
pub fn layoutSubtree(tree: *BoxTree, doc: *dom.Document, target: *LayoutBox) LayoutError!void {
    tree.syncIntrinsicSettings(doc);
    var ctx = LayoutContext{
        .doc = doc,
        .allocator = tree.scratch.allocator(),
        .line_ellipses = &tree.line_ellipses,
        .list_markers = &tree.list_markers,
        .tables = linebreak.LineBreakTables.value(),
        .intrinsic_epoch = tree.intrinsic_epoch,
    };
    const containing = containingBlockRect(target) orelse Rect{
        .w = Unit.fromUsize(doc.cols),
        .h = Unit.fromUsize(doc.rows),
    };
    try layoutAbsolute(&ctx, target, containing);
    try layoutOutOfFlow(&ctx, target, target.padding_rect);
    clearNeedsLayoutSubtree(target);
    // `layoutSubtree` intentionally keeps scratch alive for clean boxes, so
    // growth is bounded here instead: crossing the budget schedules the full
    // rebuild that resets both arenas on the next ensureLayout.
    tree.checkLayoutScratchBudget();
}

fn containingBlockRect(target: *const LayoutBox) ?Rect {
    var current = target.parent;
    while (current) |parent| {
        if (parent.kind == .initial_containing_block) return parent.padding_rect;
        if (parent.style.position != .static) return parent.padding_rect;
        current = parent.parent;
    }
    return null;
}

const Sizing = enum { definite, shrink_to_fit, indefinite };

const Constraints = struct {
    /// Space available to the margin box.
    width: Unit = Unit.zero,
    width_sizing: Sizing = .indefinite,
    height: Unit = Unit.zero,
    height_sizing: Sizing = .indefinite,
    /// Containing block content sizes, for percentage resolution.
    owner_width: Unit = Unit.zero,
    owner_height: ?Unit = null,
};

/// Content-box sizes imposed by a flex container or an explicit caller.
const Forced = struct {
    width: ?Unit = null,
    height: ?Unit = null,
};

const Size = struct {
    width: Unit = Unit.zero,
    height: Unit = Unit.zero,
};

const LayoutContext = struct {
    doc: *dom.Document,
    allocator: std.mem.Allocator,
    line_ellipses: *box.LineEllipsisMap,
    list_markers: *box.ListMarkerMap,
    tables: linebreak.LineBreakTables,
    /// Must match `BoxTree.intrinsic_epoch`; a box cache entry from another
    /// epoch is recomputed on demand.
    intrinsic_epoch: u32,
};

const ResolvedMargins = struct {
    top: Unit,
    right: Unit,
    bottom: Unit,
    left: Unit,
    top_auto: bool,
    right_auto: bool,
    bottom_auto: bool,
    left_auto: bool,

    fn horizontal(self: ResolvedMargins) Unit {
        return self.left.add(self.right);
    }

    fn vertical(self: ResolvedMargins) Unit {
        return self.top.add(self.bottom);
    }

    fn main(self: ResolvedMargins, row: bool) Unit {
        return if (row) self.horizontal() else self.vertical();
    }

    fn cross(self: ResolvedMargins, row: bool) Unit {
        return if (row) self.vertical() else self.horizontal();
    }

    fn mainLead(self: ResolvedMargins, row: bool) Unit {
        return if (row) self.left else self.top;
    }

    fn mainTrail(self: ResolvedMargins, row: bool) Unit {
        return if (row) self.right else self.bottom;
    }

    fn crossLead(self: ResolvedMargins, row: bool) Unit {
        return if (row) self.top else self.left;
    }

    fn crossTrail(self: ResolvedMargins, row: bool) Unit {
        return if (row) self.bottom else self.right;
    }

    fn mainLeadAuto(self: ResolvedMargins, row: bool) bool {
        return if (row) self.left_auto else self.top_auto;
    }

    fn mainTrailAuto(self: ResolvedMargins, row: bool) bool {
        return if (row) self.right_auto else self.bottom_auto;
    }

    fn crossLeadAuto(self: ResolvedMargins, row: bool) bool {
        return if (row) self.top_auto else self.left_auto;
    }

    fn crossTrailAuto(self: ResolvedMargins, row: bool) bool {
        return if (row) self.bottom_auto else self.right_auto;
    }
};

fn resolveDimension(dimension: ComputedDimension, base: ?Unit) ?Unit {
    return switch (dimension) {
        .auto => null,
        .cells => |value| value,
        .percent => |percent| if (base) |value| value.mulFloat(@as(f64, percent) / 100.0) else null,
    };
}

pub fn resolve(dimension: Dimension, base: Unit) ?Unit {
    return resolveDimension(ComputedDimension.fromDecl(dimension), base);
}

/// Clamps a content-box width by the style's min/max bounds. The minimum wins
/// when both resolve. `base == null` means percentages are unresolved, which is
/// the case during intrinsic measurement.
fn constrainContentWidth(style: Style, value: Unit, base: ?Unit) Unit {
    var width = value.max(Unit.zero);
    if (resolveDimension(style.max_width, base)) |maximum| {
        width = width.min(maximum.max(Unit.zero));
    }
    if (resolveDimension(style.min_width, base)) |minimum| {
        width = width.max(minimum.max(Unit.zero));
    }
    return width;
}

fn resolveMargins(margin: style_mod.Margin) ResolvedMargins {
    return .{
        .top = margin.top.unit(),
        .right = margin.right.unit(),
        .bottom = margin.bottom.unit(),
        .left = margin.left.unit(),
        .top_auto = margin.top.isAuto(),
        .right_auto = margin.right.isAuto(),
        .bottom_auto = margin.bottom.isAuto(),
        .left_auto = margin.left.isAuto(),
    };
}

fn isOutOfFlow(style: Style) bool {
    return style.position == .absolute or style.position == .fixed;
}

fn isFlexContainer(style: Style) bool {
    return style.display == .flex or style.display == .inline_flex;
}

fn axisIsRow(style: Style) bool {
    return style.flex_direction == .row or style.flex_direction == .row_reverse;
}

fn axisIsReverse(style: Style) bool {
    return style.flex_direction == .row_reverse or
        style.flex_direction == .column_reverse;
}

fn mainGap(style: Style) Unit {
    return (if (axisIsRow(style)) style.gap.column else style.gap.row).max(Unit.zero);
}

fn crossGap(style: Style) Unit {
    return (if (axisIsRow(style)) style.gap.row else style.gap.column).max(Unit.zero);
}

fn clearLineEllipses(ctx: *LayoutContext, current: *const LayoutBox) void {
    if (ctx.line_ellipses.count() > 0) _ = ctx.line_ellipses.remove(current);
}

fn zeroBox(ctx: *LayoutContext, current: *LayoutBox) void {
    current.rect = .{};
    current.padding_rect = .{};
    current.content_rect = .{};
    clearLineEllipses(ctx, current);
}

/// Intrinsic content size of a replaced box in terminal cells. The kitty
/// placeholder table addresses at most `max_grid_index + 1` rows/columns, so a
/// larger image is capped here instead of repeating its last row/column
/// diacritic and painting the wrong part of the image.
const ImageCells = struct { width: usize, height: usize };

fn replacedCells(current: *const LayoutBox) ?ImageCells {
    const value = current.image orelse return null;
    const max_cells = image_mod.max_grid_index + 1;
    return .{
        .width = @min(@max(value.width, 1), max_cells),
        .height = @min(@max(value.height, 1), max_cells),
    };
}

/// Scales one axis of a replaced box from its intrinsic ratio, rounding up to
/// whole cells. A zero used size stays zero, as CSS gives a zero-size replaced
/// box a zero other axis.
fn scaledCells(value: usize, used: Unit, base: usize) Unit {
    if (used.raw <= 0 or value == 0 or base == 0) return Unit.zero;
    const ratio = @as(f64, @floatFromInt(value)) * used.toFloat() / @as(f64, @floatFromInt(base));
    return Unit.fromFloat(@max(1, @ceil(ratio)));
}

const LeafList = std.ArrayList(text_layout.Leaf);

fn appendTextLeaf(ctx: *LayoutContext, current: *LayoutBox, leaves: *LeafList) !void {
    // A flex/table probe may have run this box before. The authoritative
    // fragments are the ones the placing pass writes.
    current.text_fragments = &.{};
    clearLineEllipses(ctx, current);
    current.has_text_layout = true;
    current.rect = .{};
    current.padding_rect = .{};
    current.content_rect = .{};
    try leaves.append(ctx.allocator, .{ .text = .{
        .box = current,
        .data = current.text orelse "",
        .text_style = current.textStyle(),
    } });
}

fn measureAtomic(
    ctx: *LayoutContext,
    child: *LayoutBox,
    available_width: Unit,
    owner_height: ?Unit,
) LayoutError!text_layout.AtomicLeaf {
    const margin = resolveMargins(child.style.margin);
    const padding = child.style.padding.nonNegative();
    const border = style_mod.borderWidths(child.style);
    const extra_width = padding.horizontal().add(border.horizontal());
    const inner = available_width.sub(margin.horizontal()).sub(extra_width).max(Unit.zero);
    // Let layoutElement derive an auto width from a definite image height.
    // Forcing the intrinsic width here would also give the line the wrong advance.
    const content = if (child.image != null and resolveDimension(child.style.height, owner_height) != null)
        null
    else
        resolveDimension(child.style.width, available_width) orelse contentMaxWidth(ctx, child).min(inner).max(Unit.zero);
    const size = try layoutElement(
        ctx,
        child,
        Unit.zero,
        Unit.zero,
        .{
            .width = inner,
            .width_sizing = .shrink_to_fit,
            .height_sizing = .indefinite,
            .owner_width = available_width,
            .owner_height = owner_height,
        },
        .{ .width = content },
    );
    return .{
        .box = child,
        .width = size.width.add(margin.horizontal()),
        .height = size.height,
        .baseline = firstBaseline(child),
        .margin_left = margin.left,
        .margin_right = margin.right,
    };
}

fn edgeWidth(style: style_mod.ComputedStyle, side: text_layout.EdgeSide) Unit {
    const margin = resolveMargins(style.margin);
    const padding = style.padding.nonNegative();
    const border = style_mod.borderWidths(style);
    return switch (side) {
        .start => margin.left.add(padding.left).add(border.left).max(Unit.zero),
        .end => margin.right.add(padding.right).add(border.right).max(Unit.zero),
    };
}

/// Collects the leaves of an inline run. Text stays text; a non-atomic
/// `display: inline_` box contributes start/end edges and flattens its
/// children so its text breaks across lines. Inline blocks/flex boxes are
/// atomic inline items.
fn collectInlineLeaves(
    ctx: *LayoutContext,
    parent: *LayoutBox,
    available_width: Unit,
    owner_height: ?Unit,
    leaves: *LeafList,
    has_inline_element: *bool,
) LayoutError!void {
    for (parent.children.items) |child| {
        if (child.style.display == .none or child.style.display == .contents) {
            zeroBox(ctx, child);
            continue;
        }
        if (isOutOfFlow(child.style)) continue;
        switch (child.kind) {
            .text => try appendTextLeaf(ctx, child, leaves),
            .element, .anonymous_flex_item, .anonymous_inline => {
                // A replaced element is one atomic inline-level item: its
                // content does not break across lines. This includes the
                // `display: inline` initial value, where CSS replaces the box
                // rather than flattening its content.
                if (child.image != null) {
                    const atomic = try measureAtomic(ctx, child, available_width, owner_height);
                    try leaves.append(ctx.allocator, .{ .atomic = atomic });
                    continue;
                }
                const inline_box = child.displayInline();
                if (inline_box) {
                    if (child.kind == .element and child.style.display == .inline_) {
                        has_inline_element.* = true;
                    }
                    child.rect = .{};
                    child.padding_rect = .{};
                    child.content_rect = .{};
                    child.text_fragments = &.{};
                    child.has_text_layout = false;
                    child.inline_fragments = &.{};
                    clearLineEllipses(ctx, child);
                    const start_width = if (child.style.display == .inline_)
                        edgeWidth(child.style, .start)
                    else
                        Unit.zero;
                    if (start_width.raw > 0) {
                        try leaves.append(ctx.allocator, .{ .edge = .{
                            .box = child,
                            .margin = resolveMargins(child.style.margin).left,
                            .border = style_mod.borderWidthsPtr(&child.style).left,
                            .padding = child.style.padding.nonNegative().left,
                            .side = .start,
                        } });
                    }
                    try collectInlineLeaves(ctx, child, available_width, owner_height, leaves, has_inline_element);
                    const end_width = if (child.style.display == .inline_)
                        edgeWidth(child.style, .end)
                    else
                        Unit.zero;
                    if (end_width.raw > 0) {
                        try leaves.append(ctx.allocator, .{ .edge = .{
                            .box = child,
                            .margin = resolveMargins(child.style.margin).right,
                            .border = style_mod.borderWidthsPtr(&child.style).right,
                            .padding = child.style.padding.nonNegative().right,
                            .side = .end,
                        } });
                    }
                } else {
                    const atomic = try measureAtomic(ctx, child, available_width, owner_height);
                    try leaves.append(ctx.allocator, .{ .atomic = atomic });
                }
            },
            .initial_containing_block => {},
        }
    }
}

fn addTextFragment(ctx: *LayoutContext, node_box: *LayoutBox, fragment: box.TextFragment) !void {
    const old = node_box.text_fragments;
    const next = try ctx.allocator.alloc(box.TextFragment, old.len + 1);
    @memcpy(next[0..old.len], old);
    next[old.len] = fragment;
    node_box.text_fragments = next;
}

fn addInlineFragment(ctx: *LayoutContext, node_box: *LayoutBox, fragment: box.InlineFragment) !void {
    const old = node_box.inline_fragments;
    const next = try ctx.allocator.alloc(box.InlineFragment, old.len + 1);
    @memcpy(next[0..old.len], old);
    next[old.len] = fragment;
    node_box.inline_fragments = next;
}

const InlineExtent = struct {
    box: *LayoutBox,
    min_x: Unit,
    max_x: Unit,
};

fn placeInlineFragments(ctx: *LayoutContext, run: *LayoutBox, wrapped: text_layout.Wrapped) !void {
    if (run.kind == .text) return;
    var extents: std.ArrayList(InlineExtent) = .empty;
    defer extents.deinit(ctx.allocator);
    var extent_index: std.AutoHashMapUnmanaged(*LayoutBox, usize) = .empty;
    defer extent_index.deinit(ctx.allocator);

    for (wrapped.lines) |line| {
        extents.clearRetainingCapacity();
        const use_map = line.segments.len > 8;
        if (use_map) extent_index.clearRetainingCapacity();

        for (line.segments) |segment| {
            if (segment.kind == .edge) continue;
            const left = segment.x;
            const right = segment.x.add(segment.width);
            var ancestor = segment.box.?.parent;
            while (ancestor) |current| : (ancestor = current.parent) {
                if (current == run) break;
                // Fragmented wrappers (including anonymous runs inside an
                // inline element) still need a non-empty box so the painter
                // descends into their fragments.
                current.rect = Rect.unite(current.rect, .{
                    .x = segment.x,
                    .y = segment.y,
                    .w = segment.width,
                    .h = Unit.one,
                });
                if (current.kind != .element or current.style.display != .inline_) continue;
                if (use_map) {
                    const gop = try extent_index.getOrPut(ctx.allocator, current);
                    if (gop.found_existing) {
                        const extent = &extents.items[gop.value_ptr.*];
                        extent.min_x = extent.min_x.min(left);
                        extent.max_x = extent.max_x.max(right);
                    } else {
                        gop.value_ptr.* = extents.items.len;
                        try extents.append(ctx.allocator, .{
                            .box = current,
                            .min_x = left,
                            .max_x = right,
                        });
                    }
                } else {
                    var found = false;
                    for (extents.items) |*extent| {
                        if (extent.box != current) continue;
                        extent.min_x = extent.min_x.min(left);
                        extent.max_x = extent.max_x.max(right);
                        found = true;
                        break;
                    }
                    if (!found) {
                        try extents.append(ctx.allocator, .{
                            .box = current,
                            .min_x = left,
                            .max_x = right,
                        });
                    }
                }
            }
        }
        for (extents.items) |extent| {
            const padding = extent.box.style.padding.nonNegative();
            const border = style_mod.borderWidthsPtr(&extent.box.style);
            const rect = Rect{
                .x = extent.min_x.sub(padding.left).sub(border.left),
                .y = line.y.sub(padding.top).sub(border.top),
                .w = extent.max_x.sub(extent.min_x).max(Unit.zero).add(padding.horizontal()).add(border.horizontal()),
                .h = line.height.add(padding.vertical()).add(border.vertical()),
            };

            try addInlineFragment(ctx, extent.box, .{
                .x = rect.x,
                .y = rect.y,
                .w = rect.w,
                .h = rect.h,
            });
            extent.box.rect = Rect.unite(extent.box.rect, rect);
            extent.box.padding_rect = extent.box.rect.inset(border);
            extent.box.content_rect = extent.box.padding_rect.inset(padding);
        }
    }
}

fn applyWrapped(
    ctx: *LayoutContext,
    run: *LayoutBox,
    wrapped: text_layout.Wrapped,
    x: Unit,
    y: Unit,
    available_width: Unit,
    has_inline_element: bool,
) LayoutError!Unit {
    // The block's text-overflow property applies to its inline formatting
    // context, not to descendant block/flex items and not to layout sizing.
    clearLineEllipses(ctx, run);
    if (run.parent) |container| {
        if (container.style.overflow != .visible and container.style.text_overflow == .ellipsis) {
            const ellipses = try text_layout.lineEllipses(ctx.allocator, ctx.doc, wrapped, x, available_width);
            if (ellipses.len > 0) try ctx.line_ellipses.put(ctx.allocator, run, ellipses);
        }
    }

    // Fast path for a multi-line run whose text segments all belong to one
    // text box (e.g., a wrapped paragraph): allocate its fragment slice once
    // instead of growing `old.len + 1` per line.
    var single_text_box: ?*LayoutBox = null;
    var single_text_count: usize = 0;
    if (wrapped.lines.len > 1) {
        var multi_box = false;
        for (wrapped.lines) |line| {
            for (line.segments) |segment| {
                if (segment.kind != .text) continue;
                if (single_text_box == null) {
                    single_text_box = segment.box;
                } else if (single_text_box.? != segment.box) {
                    multi_box = true;
                    break;
                }
                single_text_count += 1;
            }
            if (multi_box) break;
        }
        if (multi_box) single_text_box = null;
    }

    var single_fragments: []box.TextFragment = &.{};
    var single_write: usize = 0;
    if (single_text_box) |target| {
        single_fragments = try ctx.allocator.alloc(box.TextFragment, single_text_count);
        target.text_fragments = single_fragments;
    }

    var text_column = Unit.zero;
    if (run.parent) |parent| {
        if (parent.style.display == .list_item) if (ctx.list_markers.getPtr(parent)) |marker| {
            text_column = marker.width;
            if (wrapped.lines.len > 0 and parent.children.items[0] == run) {
                const first = wrapped.lines[0];
                marker.line_offset = first.y.add(first.text_top).sub(parent.content_rect.y);
            }
        };
    }
    for (wrapped.lines) |line| {
        for (line.segments) |segment| {
            switch (segment.kind) {
                .text => {
                    const frag = box.TextFragment{
                        .text = segment.text,
                        .text_column = text_column,
                        .x = segment.x,
                        .y = segment.y,
                        .width = segment.width,
                    };
                    text_column = text_column.add(segment.advance);
                    if (single_text_box != null and segment.box == single_text_box.?) {
                        single_fragments[single_write] = frag;
                        single_write += 1;
                    } else {
                        try addTextFragment(ctx, segment.box.?, frag);
                    }
                    const current = segment.box.?;
                    current.rect = Rect.unite(current.rect, .{
                        .x = segment.x,
                        .y = segment.y,
                        .w = segment.width,
                        .h = Unit.one,
                    });
                    current.padding_rect = current.rect;
                    current.content_rect = current.rect;
                },
                .atomic => {
                    const child = segment.box.?;
                    const padding = child.style.padding.nonNegative();
                    const border = style_mod.borderWidthsPtr(&child.style);
                    const content_width = segment.width.sub(padding.horizontal()).sub(border.horizontal()).max(Unit.zero);
                    _ = try layoutElement(
                        ctx,
                        child,
                        segment.x,
                        segment.y,
                        .{
                            .width = available_width,
                            .width_sizing = .indefinite,
                            .height_sizing = .indefinite,
                            .owner_width = available_width,
                            .owner_height = null,
                        },
                        .{ .width = content_width },
                    );
                },
                .edge => {},
            }
        }
    }

    if (has_inline_element) try placeInlineFragments(ctx, run, wrapped);

    if (run.kind != .text) {
        run.rect = .{
            .x = x,
            .y = y,
            .w = if (wrapped.wrapped) available_width else wrapped.max_line_width,
            .h = wrapped.height,
        };
        run.padding_rect = run.rect;
        run.content_rect = run.rect;
    }
    return wrapped.height;
}

fn layoutInlineRun(
    ctx: *LayoutContext,
    run: *LayoutBox,
    x: Unit,
    y: Unit,
    available_width: Unit,
    owner_height: ?Unit,
) LayoutError!Unit {
    var leaves: LeafList = .empty;
    defer leaves.deinit(ctx.allocator);
    var has_inline_element = false;
    try collectInlineLeaves(ctx, run, available_width, owner_height, &leaves, &has_inline_element);
    if (leaves.items.len == 0) {
        zeroBox(ctx, run);
        return Unit.zero;
    }
    const wrapped = try text_layout.layoutRun(.{
        .allocator = ctx.allocator,
        .doc = ctx.doc,
        .tables = &ctx.tables,
        .text_style = run.textStyle(),
        .text_align = run.style.text_align,
        .max_width = available_width,
        .tab_size = ctx.doc.tab_size,
        .origin_x = x,
        .origin_y = y,
    }, leaves.items);
    return applyWrapped(ctx, run, wrapped, x, y, available_width, has_inline_element);
}

fn layoutTextContent(
    ctx: *LayoutContext,
    current: *LayoutBox,
    x: Unit,
    y: Unit,
    available_width: Unit,
    owner_height: ?Unit,
    text_align: style_mod.TextAlign,
) LayoutError!Unit {
    var leaves: LeafList = .empty;
    defer leaves.deinit(ctx.allocator);
    _ = owner_height;
    try appendTextLeaf(ctx, current, &leaves);
    const wrapped = try text_layout.layoutRun(.{
        .allocator = ctx.allocator,
        .doc = ctx.doc,
        .tables = &ctx.tables,
        .text_style = current.textStyle(),
        .text_align = text_align,
        .max_width = available_width,
        .tab_size = ctx.doc.tab_size,
        .origin_x = x,
        .origin_y = y,
    }, leaves.items);
    return applyWrapped(ctx, current, wrapped, x, y, available_width, false);
}

/// Max-content width of the box's content (excluding padding, border and
/// margins). Percentages are treated as auto during intrinsic measurement.
/// Out-of-flow children do not contribute.
///
/// The value is independent of the containing block and is cached per box for
/// the current intrinsic epoch. Any style/text/structure mutation clears the
/// changed box and its ancestors; measurement-setting changes bump the epoch.
fn contentMaxWidth(ctx: *const LayoutContext, current: *LayoutBox) Unit {
    if (current.max_content_epoch == ctx.intrinsic_epoch) return current.max_content_width;
    const value = computeContentMaxWidth(ctx, current);
    current.max_content_width = value;
    current.max_content_epoch = ctx.intrinsic_epoch;
    return current.max_content_width;
}

fn computeContentMaxWidth(ctx: *const LayoutContext, current: *const LayoutBox) Unit {
    const content = switch (current.kind) {
        .initial_containing_block => return Unit.zero,
        .text => return text_layout.maxContentWidth(
            ctx.doc,
            current.text orelse "",
            current.textStyle(),
            ctx.doc.tab_size,
        ),
        .anonymous_inline => blk: {
            var total: Unit = Unit.zero;
            for (current.children.items) |child| {
                if (!contributesToFlow(child)) continue;
                total = total.add(outerMaxWidth(ctx, child));
            }
            break :blk total;
        },
        .element, .anonymous_flex_item => blk: {
            if (current.style.width == .cells) {
                break :blk current.style.width.cells;
            }
            // A definite height transfers through the intrinsic ratio even
            // when probing the width of an enclosing inline-block.
            if (replacedCells(current)) |cells| {
                if (current.style.width == .auto and current.style.height == .cells)
                    break :blk scaledCells(cells.width, current.style.height.cells, cells.height);
                break :blk Unit.fromUsize(cells.width);
            }
            const style = current.style;
            if (isFlexContainer(style)) {
                if (axisIsRow(style)) {
                    var total: Unit = Unit.zero;
                    var count: usize = 0;
                    for (current.children.items) |child| {
                        if (!contributesToFlow(child)) continue;
                        if (count > 0) total = total.add(mainGap(style));
                        total = total.add(flexItemOuterWidth(ctx, child));
                        count += 1;
                    }
                    break :blk total;
                }
                var widest: Unit = Unit.zero;
                for (current.children.items) |child| {
                    if (!contributesToFlow(child)) continue;
                    widest = widest.max(outerMaxWidth(ctx, child));
                }
                break :blk widest;
            }
            // A block container's inline formatting context is one
            // unbreakable max-content run; block-level children end the run.
            var widest: Unit = Unit.zero;
            var inline_total: Unit = Unit.zero;
            for (current.children.items) |child| {
                if (!contributesToFlow(child)) continue;
                const is_inline_child = child.kind == .text or child.kind == .anonymous_inline or
                    child.style.display == .inline_ or child.style.display == .inline_block or
                    child.style.display == .inline_flex;
                if (is_inline_child) {
                    inline_total = inline_total.add(outerMaxWidth(ctx, child));
                } else {
                    widest = widest.max(inline_total);
                    inline_total = Unit.zero;
                    widest = widest.max(outerMaxWidth(ctx, child));
                }
            }
            break :blk widest.max(inline_total);
        },
    };
    return switch (current.kind) {
        .element, .anonymous_flex_item => constrainContentWidth(current.style, content, null),
        else => content,
    };
}

fn contributesToFlow(current: *const LayoutBox) bool {
    return current.style.display != .none and
        current.style.display != .contents and
        !isOutOfFlow(current.style);
}

/// Border-box plus margin width, used for intrinsic flex and block sizing.
fn outerMaxWidth(ctx: *const LayoutContext, current: *LayoutBox) Unit {
    switch (current.kind) {
        .initial_containing_block => return Unit.zero,
        .text => return contentMaxWidth(ctx, current),
        .anonymous_inline => return contentMaxWidth(ctx, current),
        .element, .anonymous_flex_item => {
            const padding = current.style.padding.nonNegative();
            const border = style_mod.borderWidths(current.style);
            const margin = resolveMargins(current.style.margin);
            return contentMaxWidth(ctx, current).add(padding.horizontal()).add(border.horizontal()).add(margin.horizontal());
        },
    }
}

/// Max-content outer width of a flex item, honouring a cell-valued
/// `flex_basis` the same way the flex pass does.
fn flexItemOuterWidth(ctx: *const LayoutContext, current: *LayoutBox) Unit {
    const padding = current.style.padding.nonNegative();
    const border = style_mod.borderWidths(current.style);
    const margin = resolveMargins(current.style.margin);
    const content = switch (current.style.flex_basis) {
        .cells => |value| constrainContentWidth(current.style, value, null),
        else => contentMaxWidth(ctx, current),
    };
    return content.add(padding.horizontal()).add(border.horizontal()).add(margin.horizontal());
}

/// Content width that a block-level box would use for auto-margin centering.
/// Returns null when the box has no definite or max-clamped width (plain
/// `width:auto` fills the containing block, so auto margins resolve to zero).
fn blockMarginedContentWidth(
    style: Style,
    owner_width: Unit,
    margin: ResolvedMargins,
    extra_width: Unit,
) ?Unit {
    if (resolveDimension(style.width, owner_width)) |width| {
        return constrainContentWidth(style, width, owner_width);
    }
    if (resolveDimension(style.max_width, owner_width) != null) {
        const inner = owner_width.sub(margin.horizontal()).sub(extra_width).max(Unit.zero);
        return constrainContentWidth(style, inner, owner_width);
    }
    return null;
}

fn layoutBlockChildren(
    ctx: *LayoutContext,
    parent: *LayoutBox,
    content: Rect,
    owner_height: ?Unit,
) LayoutError!Unit {
    var block_y = content.y;
    for (parent.children.items) |child| {
        if (child.style.display == .none or child.style.display == .contents) {
            zeroBox(ctx, child);
            continue;
        }
        if (isOutOfFlow(child.style)) continue;

        switch (child.kind) {
            .anonymous_inline => {
                block_y = block_y.add(try layoutInlineRun(
                    ctx,
                    child,
                    content.x,
                    block_y,
                    content.w,
                    owner_height,
                ));
            },
            .text => {
                block_y = block_y.add(try layoutTextContent(
                    ctx,
                    child,
                    content.x,
                    block_y,
                    content.w,
                    owner_height,
                    child.textStyle().text_align,
                ));
            },
            .element, .anonymous_flex_item => {
                const margin = resolveMargins(child.style.margin);
                const padding = child.style.padding.nonNegative();
                const border = style_mod.borderWidths(child.style);

                var auto_offset: Unit = Unit.zero;
                if (margin.left_auto or margin.right_auto) {
                    if (blockMarginedContentWidth(
                        child.style,
                        content.w,
                        margin,
                        padding.horizontal().add(border.horizontal()),
                    )) |width| {
                        const outer = width.add(padding.horizontal()).add(border.horizontal()).add(margin.horizontal());
                        const free = content.w.sub(outer);
                        if (free.raw > 0) {
                            if (margin.left_auto and margin.right_auto) {
                                auto_offset = free.divInt(2);
                            } else if (margin.left_auto) {
                                auto_offset = free;
                            }
                        }
                    }
                }

                const relative_x = if (child.style.position == .relative)
                    resolveDimension(child.style.left, content.w) orelse Unit.zero
                else
                    Unit.zero;
                const relative_y = if (child.style.position == .relative)
                    resolveDimension(
                        child.style.top,
                        owner_height orelse content.h,
                    ) orelse Unit.zero
                else
                    Unit.zero;
                const origin_y = block_y.add(margin.top);
                const size = try layoutElement(
                    ctx,
                    child,
                    content.x.add(margin.left).add(auto_offset).add(relative_x).add(child.style.translate_x),
                    origin_y.add(relative_y).add(child.style.translate_y),
                    .{
                        .width = content.w,
                        .width_sizing = .definite,
                        .height_sizing = .indefinite,
                        .owner_width = content.w,
                        .owner_height = owner_height,
                    },
                    .{},
                );
                block_y = origin_y.add(size.height).add(margin.bottom);
            },
            .initial_containing_block => {},
        }
    }
    return block_y.sub(content.y);
}

fn layoutElement(
    ctx: *LayoutContext,
    current: *LayoutBox,
    x: Unit,
    y: Unit,
    constraints: Constraints,
    forced: Forced,
) LayoutError!Size {
    const style = current.style;
    if (style.display == .none or style.display == .contents) {
        zeroBox(ctx, current);
        return .{};
    }

    const margin = resolveMargins(style.margin);
    const padding = style.padding.nonNegative();
    const border = style_mod.borderWidths(style);
    const extra_width = padding.horizontal().add(border.horizontal());
    const extra_height = padding.vertical().add(border.vertical());

    var content_width: Unit = Unit.zero;
    // True when neither the caller nor the style fixed the width, so a replaced
    // element falls back to its intrinsic width or its intrinsic ratio.
    var width_auto = false;
    if (forced.width) |width| {
        content_width = width.max(Unit.zero);
    } else if (resolveDimension(style.width, constraints.owner_width)) |width| {
        content_width = width.max(Unit.zero);
    } else if (replacedCells(current)) |cells| {
        // A replaced element with `width: auto` uses its intrinsic width; it
        // does not fill a definite containing block.
        content_width = Unit.fromUsize(cells.width);
        width_auto = true;
    } else switch (constraints.width_sizing) {
        .definite => {
            content_width = constraints.width.sub(margin.horizontal()).sub(extra_width).max(Unit.zero);
        },
        .shrink_to_fit => {
            const inner = constraints.width.sub(margin.horizontal()).sub(extra_width).max(Unit.zero);
            content_width = contentMaxWidth(ctx, current).min(inner).max(Unit.zero);
        },
        .indefinite => content_width = contentMaxWidth(ctx, current).max(Unit.zero),
    }
    if (replacedCells(current) == null) {
        content_width = constrainContentWidth(style, content_width, constraints.owner_width);
    }

    var content_height: Unit = Unit.zero;
    var height_auto = false;
    if (forced.height) |height| {
        content_height = height.max(Unit.zero);
    } else if (resolveDimension(style.height, constraints.owner_height)) |height| {
        content_height = height.max(Unit.zero);
    } else if (replacedCells(current)) |cells| {
        // Replaced content keeps its intrinsic height instead of filling a
        // definite containing block; an auto height is resolved from the used
        // width below.
        content_height = Unit.fromUsize(cells.height);
        height_auto = true;
    } else switch (constraints.height_sizing) {
        .definite => {
            content_height = constraints.height.sub(margin.vertical()).sub(extra_height).max(Unit.zero);
        },
        .shrink_to_fit, .indefinite => height_auto = true,
    }

    if (replacedCells(current)) |cells| {
        if (width_auto and !height_auto) {
            // `height` is definite and `width` is auto: derive the width from
            // the intrinsic ratio.
            content_width = scaledCells(cells.width, content_height, cells.height);
        }
        content_width = constrainContentWidth(style, content_width, constraints.owner_width);
        if (height_auto) {
            // `width` is now the used content width (possibly constrained by
            // the caller, `min_width`/`max_width` or a shrink-to-fit line).
            content_height = scaledCells(cells.height, content_width, cells.width);
            height_auto = false;
        }
    }

    current.rect = .{
        .x = x,
        .y = y,
        .w = content_width.add(extra_width),
        .h = content_height.add(extra_height),
    };
    current.padding_rect = current.rect.inset(border);
    current.content_rect = current.padding_rect.inset(padding);

    if (style.display == .list_item) {
        if (ctx.list_markers.getPtr(current)) |marker| marker.line_offset = Unit.zero;
    }
    if (style.display == .table) {
        const grid = try table.Grid.solve(ctx.allocator, ctx.doc, current, content_width.snap(), style.width != .auto or forced.width != null);
        if (style.width == .auto and forced.width == null) {
            content_width = Unit.fromUsize(grid.width);
            current.rect.w = content_width.add(extra_width);
            current.padding_rect = current.rect.inset(border);
            current.content_rect = current.padding_rect.inset(padding);
        }
        const used_height = try layoutTable(ctx, current, grid, null);
        if (height_auto) content_height = used_height;
    } else if (style.display == .table_row and current.owner != null and current.owner.?.tableRow() != null) {
        const fragment = current.owner.?.tableRow().?;
        const grid = try table.Grid.single(ctx.allocator, current, fragment);
        const used_height = try layoutTable(ctx, current, grid, fragment);
        if (height_auto) content_height = used_height;
    } else if (isFlexContainer(style)) {
        const used_height = try layoutFlex(
            ctx,
            current,
            current.content_rect,
            if (!height_auto) content_height else null,
        );
        if (height_auto) content_height = used_height;
    } else {
        const used_height = try layoutBlockChildren(
            ctx,
            current,
            current.content_rect,
            if (!height_auto) content_height else null,
        );
        if (height_auto) content_height = used_height;
    }

    if (height_auto) {
        // Even an empty item has the line occupied by its outside marker.
        if (style.display == .list_item) content_height = content_height.max(Unit.one);
        current.rect.h = content_height.add(extra_height);
        current.padding_rect = current.rect.inset(border);
        current.content_rect = current.padding_rect.inset(padding);
    }

    if (current.owner) |node| {
        if (node.isTag(.hr) and current.content_rect.w.raw > 0) {
            const width = current.content_rect.w;
            current.text_fragments = try ctx.allocator.dupe(box.TextFragment, &.{.{
                .x = current.content_rect.x,
                .y = current.content_rect.y,
                .width = width,
                .text = try table.horizontalRule(ctx.allocator, width.snap()),
            }});
        } else if (node.isTag(.blockquote) or node.summaryOwner() != null) {
            const quote = node.isTag(.blockquote);
            const count = if (quote) content_height.snap() else @min(1, content_height.snap());
            const glyph = std.mem.trimEnd(u8, if (quote) dom.quote_prefix else dom.disclosure(node.summaryOwner().?.getAttribute("open") != null), " ");
            const fragments = try ctx.allocator.alloc(box.TextFragment, count);
            for (fragments, 0..) |*fragment, i| fragment.* = .{
                .text = glyph,
                .x = current.padding_rect.x,
                .y = current.content_rect.y.add(Unit.fromUsize(i)),
                .width = Unit.one,
            };
            current.text_fragments = fragments;
        }
    }
    return .{ .width = content_width.add(extra_width), .height = content_height.add(extra_height) };
}

fn setTableRect(current: *LayoutBox, rect: Rect) void {
    current.rect = rect;
    current.padding_rect = rect;
    current.content_rect = rect;
}

fn layoutTable(ctx: *LayoutContext, current: *LayoutBox, grid: table.Grid, fragment: ?dom.TableRow) LayoutError!Unit {
    current.text_fragments = &.{};
    const origin = current.content_rect;
    const width = Unit.fromUsize(grid.width);
    if (fragment) |piece| switch (piece.kind) {
        .top, .middle, .bottom => {
            const line = try grid.rule(ctx.allocator, switch (piece.kind) {
                .top => .top,
                .middle => .middle,
                else => .bottom,
            });
            current.text_fragments = try ctx.allocator.dupe(box.TextFragment, &.{.{ .x = origin.x, .y = origin.y, .width = width, .text = line }});
            return Unit.one;
        },
        else => {},
    };
    if (grid.rows.len == 0) return Unit.zero;
    var y = origin.y;
    var borders: std.ArrayList(box.TextFragment) = .empty;
    for (current.children.items) |group| {
        if (group.style.display == .table_row_group) setTableRect(group, .{});
    }
    for (grid.rows, 0..) |row, index| {
        if (fragment == null and (index == 0 or (grid.rows[index - 1].header and !row.header))) {
            try borders.append(ctx.allocator, .{
                .x = origin.x,
                .y = y,
                .width = width,
                .text = try grid.rule(ctx.allocator, if (index == 0) .top else .middle),
            });
            y = y.add(Unit.one);
        }
        var height = Unit.one;
        var x = origin.x;
        const count = @min(grid.widths.len, row.cells.len);
        for (grid.widths[0..count], row.cells[0..count]) |w, cell| {
            const span = Unit.fromUsize(w);
            // The cell owns both insets. A drag starting just past its last
            // glyph must still hit that cell, including in the last column.
            const size = try layoutElement(ctx, cell, x.add(Unit.one), y, .{ .width = span, .owner_width = span, .width_sizing = .definite }, .{ .width = span });
            height = height.max(size.height);
            x = x.add(Unit.fromUsize(w + 3));
        }
        for (row.cells) |cell| {
            cell.rect.h = height;
            cell.padding_rect.h = height;
            cell.content_rect.h = height;
        }
        if (fragment == null) setTableRect(row.node, .{ .x = origin.x, .y = y, .w = width, .h = height });
        if (row.group) |group| setTableRect(group, Rect.unite(group.rect, row.node.rect));
        for (0..height.snap()) |offset| {
            const line = y.add(Unit.fromUsize(offset));
            x = origin.x;
            try borders.append(ctx.allocator, .{ .x = x, .y = line, .width = Unit.one, .text = "│" });
            for (grid.widths) |w| {
                x = x.add(Unit.fromUsize(w + 3));
                try borders.append(ctx.allocator, .{ .x = x, .y = line, .width = Unit.one, .text = "│" });
            }
        }
        y = y.add(height);
    }
    if (fragment == null) {
        try borders.append(ctx.allocator, .{ .x = origin.x, .y = y, .width = width, .text = try grid.rule(ctx.allocator, .bottom) });
        y = y.add(Unit.one);
    }
    current.text_fragments = borders.items;
    return y.sub(origin.y);
}

const FlexItem = struct {
    box: *LayoutBox,
    margin: ResolvedMargins,
    extra_width: Unit,
    extra_height: Unit,
    item_align: style_mod.AlignItems,

    /// Flex base and resolved target, both border-box main sizes.
    base_main: Unit,
    target_main: Unit,
    /// Border-box main-axis bounds. They default to unconstrained so the
    /// column main axis (height) keeps its existing behaviour.
    main_min: Unit = Unit.zero,
    main_max: Unit = Unit.max_val,
    frozen: bool = false,
    clamp_dir: i8 = 0,

    /// Content-box cross size before stretching.
    content_cross: Unit = Unit.zero,
    /// Border-box cross size after stretching.
    final_cross: Unit = Unit.zero,

    baseline: Unit = Unit.zero,
    main_pos: Unit = Unit.zero,
    cross_rel: Unit = Unit.zero,
    /// True when Pass 1 (column base_main probe) already laid out `box` at (0, 0).
    laid_out_pass1: bool = false,
    pass1_height: Unit = Unit.zero,
    /// True when Pass 2 already laid out `box` at (0, 0) with a definite height
    /// (or with no percentage-height descendants), so Pass 3 can translate in
    /// place when final dimensions match.
    pass2_reusable: bool = false,

    fn extraMain(self: *const FlexItem, row: bool) Unit {
        return if (row) self.extra_width else self.extra_height;
    }

    fn extraCross(self: *const FlexItem, row: bool) Unit {
        return if (row) self.extra_height else self.extra_width;
    }

    fn baseFactor(self: *const FlexItem, growing: bool) f64 {
        if (growing) return @max(0, self.box.style.flex_grow);
        return @as(f64, @max(0, self.box.style.flex_shrink)) * self.base_main.toFloat();
    }

    fn clampMainSize(self: *const FlexItem, row: bool, value: Unit) Unit {
        const floor = self.extraMain(row).max(self.main_min);
        const ceiling = floor.max(self.main_max);
        return value.min(ceiling).max(floor);
    }
};

const FlexLine = struct {
    start: usize,
    count: usize,
    main: Unit = Unit.zero,
    cross: Unit = Unit.zero,
    extra: Unit = Unit.zero,
    cross_start: Unit = Unit.zero,
};

fn resolvedAlign(container: Style, item: Style) style_mod.AlignItems {
    return switch (item.align_self) {
        .auto => container.align_items,
        .stretch => .stretch,
        .flex_start => .flex_start,
        .center => .center,
        .flex_end => .flex_end,
        .baseline => .baseline,
    };
}

fn firstBaseline(current: *const LayoutBox) Unit {
    switch (current.kind) {
        .text => return Unit.zero,
        .anonymous_inline => {
            for (current.children.items) |child| {
                if (child.style.display == .none or
                    child.style.display == .contents or
                    isOutOfFlow(child.style)) continue;
                return child.rect.y.sub(current.rect.y).add(firstBaseline(child));
            }
            return Unit.zero;
        },
        .element, .anonymous_flex_item, .initial_containing_block => {
            // The baseline of an inline replaced box is its bottom edge, so
            // surrounding text sits on the image's last row.
            if (current.image != null) return current.rect.h;
            const border = style_mod.borderWidths(current.style);
            const padding = current.style.padding.nonNegative();
            for (current.children.items) |child| {
                if (child.style.display == .none or
                    child.style.display == .contents or
                    isOutOfFlow(child.style)) continue;
                return child.rect.y.sub(current.rect.y).add(firstBaseline(child));
            }
            return border.top.add(padding.top);
        },
    }
}

fn itemCrossDefined(style: Style, row: bool, cross_owner: ?Unit) bool {
    const dimension = if (row) style.height else style.width;
    return resolveDimension(dimension, cross_owner) != null;
}

fn resolveFlexibleLengths(
    items: []FlexItem,
    inner_main: ?Unit,
    main_gap_value: Unit,
    row: bool,
) void {
    const gap_total = main_gap_value.mulUsize(items.len -| 1);
    var hypothetical_total = Unit.zero;
    for (items) |item| {
        hypothetical_total = hypothetical_total.add(item.base_main).add(item.margin.main(row));
    }
    const inner = if (inner_main) |value| value.sub(gap_total) else null;
    const growing = if (inner) |value| value.raw > hypothetical_total.raw else false;

    for (items) |*item| {
        item.target_main = item.base_main;
        item.clamp_dir = 0;
        item.frozen = inner == null or item.baseFactor(growing) <= 0;
    }
    if (inner == null) return;

    var guard: usize = 0;
    while (guard <= items.len) : (guard += 1) {
        var unfrozen: usize = 0;
        var used = Unit.zero;
        for (items) |*item| {
            if (item.frozen) {
                used = used.add(item.target_main).add(item.margin.main(row));
            } else {
                used = used.add(item.base_main).add(item.margin.main(row));
                unfrozen += 1;
            }
        }
        if (unfrozen == 0) break;
        var remaining = inner.?.sub(used);
        var total_factor: f64 = 0;
        for (items) |*item| {
            if (!item.frozen) total_factor += item.baseFactor(growing);
        }
        if (total_factor <= 0) break;
        // css-flexbox-1 §9.7.1: a grow sum below one distributes only that
        // fraction of the free space.
        if (growing and total_factor < 1) remaining = remaining.mulFloat(total_factor);

        // Round cumulative edges, not each individual share. A complete
        // distribution then consumes exactly the available raw units.
        var cumulative: f64 = 0;
        var distributed = Unit.zero;
        var violation = Unit.zero;
        for (items) |*item| {
            if (item.frozen) continue;
            cumulative += item.baseFactor(growing);
            const edge = remaining.scaleByRatio(cumulative, total_factor);
            const unclamped = item.base_main.add(edge.sub(distributed));
            distributed = edge;
            const bounded = item.clampMainSize(row, unclamped);
            item.target_main = bounded;
            item.clamp_dir = if (bounded.raw > unclamped.raw) 1 else if (bounded.raw < unclamped.raw) -1 else 0;
            violation = violation.add(bounded.sub(unclamped));
        }

        const freeze_dir: i8 = if (violation.raw > 0) 1 else if (violation.raw < 0) -1 else 0;
        if (freeze_dir == 0) break;
        var froze = false;
        for (items) |*item| {
            if (!item.frozen and item.clamp_dir == freeze_dir) {
                item.frozen = true;
                froze = true;
            }
        }
        if (!froze) break;
    }
}

fn hasPercentHeightDescendant(current: *const LayoutBox) bool {
    for (current.children.items) |child| {
        if (child.style.display == .none or isOutOfFlow(child.style)) continue;
        if (child.style.height == .percent or child.style.flex_basis == .percent or
            (child.style.position == .relative and child.style.top == .percent))
        {
            return true;
        }
        if (child.style.height == .auto and hasPercentHeightDescendant(child)) return true;
    }
    return false;
}

/// Cumulative distribution avoids accumulating rounded gaps/sizes when
/// there are many items. Every share is the difference between two edges.
fn distributionEdge(total: Unit, numerator: usize, denominator: usize) Unit {
    std.debug.assert(denominator > 0);
    return total.scaleByIntRatio(numerator, denominator);
}

fn distributionShare(total: Unit, index: usize, count: usize) Unit {
    return distributionEdge(total, index + 1, count).sub(distributionEdge(total, index, count));
}

fn distributionOffset(alignment: style_mod.JustifyContent, free: Unit, index: usize, count: usize) Unit {
    const positive = free.max(Unit.zero);
    return switch (alignment) {
        .flex_start => Unit.zero,
        .flex_end => free,
        .center => free.divInt(2),
        .space_between => if (count > 1) distributionEdge(positive, index, count - 1) else Unit.zero,
        .space_around => distributionEdge(positive, index * 2 + 1, count * 2),
        .space_evenly => distributionEdge(positive, index + 1, count + 1),
    };
}

fn layoutFlex(
    ctx: *LayoutContext,
    container: *LayoutBox,
    content: Rect,
    height_defined: ?Unit,
) LayoutError!Unit {
    const style = container.style;
    const row = axisIsRow(style);
    const main_reverse = axisIsReverse(style);
    const cross_reverse = style.flex_wrap == .wrap_reverse;
    const wrap = style.flex_wrap != .nowrap;
    const allocator = ctx.allocator;
    const main_gap_value = mainGap(style);
    const cross_gap_value = crossGap(style);
    const inner_main_defined: ?Unit = if (row) content.w else height_defined;

    var items: std.ArrayList(FlexItem) = .empty;
    for (container.children.items) |child| {
        if (child.style.display == .none or child.style.display == .contents) {
            zeroBox(ctx, child);
            continue;
        }
        if (isOutOfFlow(child.style)) continue;

        const margin = resolveMargins(child.style.margin);
        const padding = child.style.padding.nonNegative();
        const border = style_mod.borderWidths(child.style);
        const extra_width = padding.horizontal().add(border.horizontal());
        const extra_height = padding.vertical().add(border.vertical());
        const item_align = resolvedAlign(style, child.style);
        const main_owner = inner_main_defined;

        var item = FlexItem{
            .box = child,
            .margin = margin,
            .extra_width = extra_width,
            .extra_height = extra_height,
            .item_align = item_align,
            .base_main = Unit.zero,
            .target_main = Unit.zero,
        };

        if (row) {
            const minimum = resolveDimension(child.style.min_width, content.w) orelse Unit.zero;
            const maximum = resolveDimension(child.style.max_width, content.w) orelse
                Unit.max_val;
            item.main_min = extra_width.add(minimum.max(Unit.zero));
            item.main_max = extra_width.add(maximum.max(Unit.zero));
        }

        const extra_main = if (row) extra_width else extra_height;
        const basis_dimension = resolveDimension(child.style.flex_basis, main_owner);
        const main_dimension = resolveDimension(
            if (row) child.style.width else child.style.height,
            main_owner,
        );

        if (basis_dimension) |basis| {
            item.base_main = item.clampMainSize(row, basis.add(extra_main));
        } else if (main_dimension) |size| {
            item.base_main = item.clampMainSize(row, size.add(extra_main));
        } else if (row) {
            item.base_main = item.clampMainSize(
                row,
                contentMaxWidth(ctx, child).add(extra_width),
            );
        } else {
            const cross_content = if (resolveDimension(child.style.width, content.w)) |width|
                width.max(Unit.zero)
            else blk: {
                const inner = content.w.sub(margin.horizontal()).sub(extra_width).max(Unit.zero);
                break :blk contentMaxWidth(ctx, child).min(inner).max(Unit.zero);
            };
            const size = try layoutElement(
                ctx,
                child,
                Unit.zero,
                Unit.zero,
                .{
                    .width_sizing = .indefinite,
                    .height_sizing = .indefinite,
                    .owner_width = content.w,
                    .owner_height = height_defined,
                },
                .{ .width = cross_content },
            );
            item.base_main = item.clampMainSize(row, size.height);
            if (child.image == null) {
                item.laid_out_pass1 = true;
                item.pass1_height = child.content_rect.h;
            }
        }

        try items.append(allocator, item);
    }

    if (items.items.len == 0) {
        return if (row) Unit.zero else height_defined orelse Unit.zero;
    }

    var lines: std.ArrayList(FlexLine) = .empty;
    var index: usize = 0;
    while (index < items.items.len) {
        var line = FlexLine{ .start = index, .count = 0 };
        var consumed: Unit = Unit.zero;
        while (index < items.items.len) {
            const item = &items.items[index];
            const outer = item.base_main.add(item.margin.main(row));
            const preceding_gap = if (line.count > 0) main_gap_value else Unit.zero;
            if (wrap and inner_main_defined != null and line.count > 0 and
                consumed.add(preceding_gap).add(outer).raw > inner_main_defined.?.raw)
            {
                break;
            }
            consumed = consumed.add(preceding_gap).add(outer);
            line.count += 1;
            index += 1;
        }
        try lines.append(allocator, line);
    }

    for (lines.items) |*line| {
        const slice = items.items[line.start .. line.start + line.count];
        resolveFlexibleLengths(slice, inner_main_defined, main_gap_value, row);
        var total: Unit = Unit.zero;
        for (slice, 0..) |item, i| {
            if (i > 0) total = total.add(main_gap_value);
            total = total.add(item.target_main).add(item.margin.main(row));
        }
        line.main = total;
    }

    // Measure every item at its resolved main size; its cross size comes from
    // the style, the content, or the line after wrapping.
    for (lines.items) |*line| {
        var widest: Unit = Unit.zero;
        for (items.items[line.start .. line.start + line.count]) |*item| {
            const content_main = if (row)
                item.target_main.sub(item.extra_width).max(Unit.zero)
            else
                item.target_main.sub(item.extra_height).max(Unit.zero);
            const size: Size = if (!row and item.laid_out_pass1 and content_main.raw == item.pass1_height.raw)
                .{ .width = item.box.rect.w, .height = item.box.rect.h }
            else
                try layoutElement(
                    ctx,
                    item.box,
                    Unit.zero,
                    Unit.zero,
                    .{
                        .width = content.w,
                        .width_sizing = .shrink_to_fit,
                        .height_sizing = .indefinite,
                        .owner_width = content.w,
                        .owner_height = height_defined,
                    },
                    .{
                        .width = if (row) content_main else null,
                        .height = if (row) null else content_main,
                    },
                );
            item.pass2_reusable = (!row and !item.laid_out_pass1) or
                (resolveDimension(item.box.style.height, height_defined) != null) or
                !hasPercentHeightDescendant(item.box);
            item.content_cross = if (row)
                size.height.sub(item.extra_height).max(Unit.zero)
            else
                size.width.sub(item.extra_width).max(Unit.zero);
            item.baseline = firstBaseline(item.box);
            const outer_cross = if (row)
                size.height.add(item.margin.vertical())
            else
                size.width.add(item.margin.horizontal());
            widest = widest.max(outer_cross);
        }
        const single_line_cross = !wrap and (if (row) height_defined != null else true);
        line.cross = if (single_line_cross)
            (if (row) height_defined.? else content.w)
        else
            widest;
    }

    var total_cross: Unit = Unit.zero;
    for (lines.items, 0..) |line, i| {
        if (i > 0) total_cross = total_cross.add(cross_gap_value);
        total_cross = total_cross.add(line.cross);
    }
    const used_height: Unit = height_defined orelse if (row)
        total_cross
    else
        lines.items[0].main;
    const resolved_cross: Unit = if (row) used_height else content.w;
    const resolved_main: Unit = if (row) content.w else used_height;

    const free_cross = resolved_cross.sub(total_cross);
    // Cross sizes after align-content's stretch is known.
    for (lines.items, 0..) |*line, i| {
        line.extra = if (lines.items.len > 1 and style.align_content == .stretch and free_cross.raw > 0)
            distributionShare(free_cross, i, lines.items.len)
        else
            Unit.zero;
        const line_cross_total = line.cross.add(line.extra);
        for (items.items[line.start .. line.start + line.count]) |*item| {
            const cross_owner: ?Unit = if (row) height_defined else content.w;
            const cross_defined = itemCrossDefined(item.box.style, row, cross_owner);
            const stretch = item.item_align == .stretch and !cross_defined and
                !item.margin.crossLeadAuto(row) and !item.margin.crossTrailAuto(row);
            var content_cross = if (stretch)
                line_cross_total.sub(item.margin.cross(row)).sub(item.extraCross(row)).max(Unit.zero)
            else
                item.content_cross;
            // Width is the cross axis in a column container, so its bounds
            // clamp both stretched and measured cross sizes.
            if (!row) {
                content_cross = constrainContentWidth(
                    item.box.style,
                    content_cross,
                    content.w,
                );
            }
            item.final_cross = content_cross.add(item.extraCross(row));
        }
    }

    // Main-axis positions within each line. Reverse directions place from the
    // opposite edge in logical coordinates, so auto margins still refer to
    // their physical side.
    const main_start = if (row) content.x else content.y;
    const main_end = main_start.add(resolved_main);
    const cross_start = if (row) content.y else content.x;
    const cross_end = cross_start.add(resolved_cross);

    for (lines.items) |*line| {
        var content_main: Unit = Unit.zero;
        for (items.items[line.start .. line.start + line.count]) |item| {
            content_main = content_main.add(item.target_main).add(item.margin.main(row));
        }
        if (line.count > 1) {
            content_main = content_main.add(main_gap_value.mulUsize(line.count - 1));
        }
        const free = resolved_main.sub(content_main);

        var auto_count: usize = 0;
        for (items.items[line.start .. line.start + line.count]) |item| {
            if (item.margin.mainLeadAuto(row)) auto_count += 1;
            if (item.margin.mainTrailAuto(row)) auto_count += 1;
        }

        const auto_margins = auto_count > 0 and free.raw > 0;
        var auto_index: usize = 0;
        var cursor = Unit.zero;
        for (items.items[line.start .. line.start + line.count], 0..) |*item, i| {
            const lead_auto = if (main_reverse)
                item.margin.mainTrailAuto(row)
            else
                item.margin.mainLeadAuto(row);
            const trail_auto = if (main_reverse)
                item.margin.mainLeadAuto(row)
            else
                item.margin.mainTrailAuto(row);
            const lead = if (main_reverse)
                item.margin.mainTrail(row)
            else
                item.margin.mainLead(row);
            const trail = if (main_reverse)
                item.margin.mainLead(row)
            else
                item.margin.mainTrail(row);

            if (lead_auto and auto_margins) {
                cursor = cursor.add(distributionShare(free, auto_index, auto_count));
                auto_index += 1;
            }
            cursor = cursor.add(lead);
            const placed = cursor.add(if (auto_margins) Unit.zero else distributionOffset(style.justify_content, free, i, line.count));
            item.main_pos = if (main_reverse)
                main_end.sub(placed).sub(item.target_main)
            else
                main_start.add(placed);
            cursor = cursor.add(item.target_main).add(trail);
            if (trail_auto and auto_margins) {
                cursor = cursor.add(distributionShare(free, auto_index, auto_count));
                auto_index += 1;
            }
            if (i + 1 < line.count) cursor = cursor.add(main_gap_value);
        }
    }

    // Cross-axis line starts and per-item cross offsets. wrap-reverse places
    // lines and items from the opposite cross edge in logical coordinates.
    var logical_cross = Unit.zero;
    for (lines.items, 0..) |*line, line_index| {
        const line_cross_total = line.cross.add(line.extra);
        const alignment: style_mod.JustifyContent = switch (style.align_content) {
            .stretch, .flex_start => .flex_start,
            .flex_end => .flex_end,
            .center => .center,
            .space_between => .space_between,
            .space_around => .space_around,
            .space_evenly => .space_evenly,
        };
        const placed = logical_cross.add(if (lines.items.len > 1)
            distributionOffset(alignment, free_cross, line_index, lines.items.len)
        else
            Unit.zero);
        line.cross_start = if (cross_reverse)
            cross_end.sub(placed).sub(line_cross_total)
        else
            cross_start.add(placed);

        var max_baseline: Unit = Unit.zero;
        var has_baseline = false;
        if (row and !cross_reverse) {
            for (items.items[line.start .. line.start + line.count]) |item| {
                if (item.item_align != .baseline) continue;
                has_baseline = true;
                max_baseline = max_baseline.max(item.margin.crossLead(row).add(item.baseline));
            }
        }

        for (items.items[line.start .. line.start + line.count]) |*item| {
            const outer_cross = item.final_cross.add(item.margin.cross(row));
            const free = line_cross_total.sub(outer_cross);
            const lead_auto = if (cross_reverse)
                item.margin.crossTrailAuto(row)
            else
                item.margin.crossLeadAuto(row);
            const trail_auto = if (cross_reverse)
                item.margin.crossLeadAuto(row)
            else
                item.margin.crossTrailAuto(row);

            var offset: Unit = Unit.zero;
            if (lead_auto and trail_auto) {
                offset = free.max(Unit.zero).divInt(2);
            } else if (lead_auto) {
                offset = free.max(Unit.zero);
            } else if (!trail_auto) {
                switch (item.item_align) {
                    .center => offset = free.divInt(2),
                    .flex_end => offset = free,
                    .baseline => {
                        if (has_baseline) {
                            offset = max_baseline.sub(item.margin.crossLead(row).add(item.baseline));
                        }
                    },
                    .stretch, .flex_start => {},
                }
            }

            // In a wrap-reverse line the logical leading margin is the
            // physical trailing one.
            const logical_lead = if (cross_reverse)
                item.margin.crossTrail(row)
            else
                item.margin.crossLead(row);
            const logical_dist = logical_lead.add(offset);
            item.cross_rel = if (cross_reverse)
                line_cross_total.sub(logical_dist).sub(item.final_cross)
            else
                logical_dist;
        }

        logical_cross = logical_cross.add(line_cross_total).add(cross_gap_value);
    }

    // Final pass: lay each item out at its placed origin so descendants and
    // absolute children get final absolute coordinates.
    for (lines.items) |line| {
        for (items.items[line.start .. line.start + line.count]) |item| {
            const content_width = if (row)
                item.target_main.sub(item.extra_width).max(Unit.zero)
            else
                item.final_cross.sub(item.extra_width).max(Unit.zero);
            const content_height = if (row)
                item.final_cross.sub(item.extra_height).max(Unit.zero)
            else
                item.target_main.sub(item.extra_height).max(Unit.zero);

            const relative_x = resolveDimension(item.box.style.left, content.w) orelse Unit.zero;
            const relative_y = resolveDimension(item.box.style.top, used_height) orelse Unit.zero;

            const origin_x = (if (row) item.main_pos else line.cross_start.add(item.cross_rel)).add(relative_x).add(item.box.style.translate_x);
            const origin_y = (if (row) line.cross_start.add(item.cross_rel) else item.main_pos).add(relative_y).add(item.box.style.translate_y);

            if (item.pass2_reusable and
                item.box.content_rect.w.raw == content_width.raw and
                item.box.content_rect.h.raw == content_height.raw)
            {
                box.shiftBox(
                    item.box,
                    ctx.line_ellipses,
                    origin_x.sub(item.box.rect.x),
                    origin_y.sub(item.box.rect.y),
                );
            } else {
                _ = try layoutElement(
                    ctx,
                    item.box,
                    origin_x,
                    origin_y,
                    .{
                        .width = content.w,
                        .width_sizing = .indefinite,
                        .height_sizing = .indefinite,
                        .owner_width = content.w,
                        .owner_height = height_defined,
                    },
                    .{ .width = content_width, .height = content_height },
                );
            }
        }
    }

    return used_height;
}

fn layoutAbsolute(
    ctx: *LayoutContext,
    current: *LayoutBox,
    containing: Rect,
) LayoutError!void {
    const style = current.style;
    const margin = resolveMargins(style.margin);
    const left = resolveDimension(style.left, containing.w) orelse Unit.zero;
    const top = resolveDimension(style.top, containing.h) orelse Unit.zero;

    _ = try layoutElement(
        ctx,
        current,
        containing.x.add(margin.left).add(left).add(style.translate_x),
        containing.y.add(margin.top).add(top).add(style.translate_y),
        .{
            .width = containing.w,
            .width_sizing = .definite,
            .height = containing.h,
            .height_sizing = .indefinite,
            .owner_width = containing.w,
            .owner_height = containing.h,
        },
        .{},
    );
}

/// Second pass: place absolutely positioned boxes once every containing block
/// has its final geometry. An in-flow positioned box establishes the
/// containing block for its absolute descendants.
fn layoutOutOfFlow(ctx: *LayoutContext, parent: *LayoutBox, containing: Rect) LayoutError!void {
    for (parent.children.items) |child| {
        if (child.style.display == .none or child.style.display == .contents) continue;
        if (isOutOfFlow(child.style)) {
            try layoutAbsolute(ctx, child, containing);
            try layoutOutOfFlow(ctx, child, child.padding_rect);
        } else {
            const child_containing = if (child.style.position != .static)
                child.padding_rect
            else
                containing;
            try layoutOutOfFlow(ctx, child, child_containing);
        }
    }
}

fn clearNeedsLayoutSubtree(current: *LayoutBox) void {
    current.needs_layout = false;
    for (current.children.items) |child| clearNeedsLayoutSubtree(child);
}
