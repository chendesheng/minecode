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
const text_engine = @import("../text/engine.zig");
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
    tree.decoration_fragments = .empty;
    tree.shaped_fragments = .empty;
    tree.shaped_runs = .empty;
    tree.overflow_bounds = .empty;
    tree.invalidateOverflowBounds();
    tree.invalidateHitCache();
    _ = tree.scratch.reset(if (tree.scratch.queryCapacity() > scratch_retain_limit) .free_all else .retain_capacity);
    tree.syncIntrinsicSettings(doc);
    var ctx = LayoutContext{
        .doc = doc,
        .allocator = tree.scratch.allocator(),
        .line_ellipses = &tree.line_ellipses,
        .list_markers = &tree.list_markers,
        .images = &tree.images,
        .decoration_fragments = &tree.decoration_fragments,
        .shaped_fragments = &tree.shaped_fragments,
        .shaped_runs = &tree.shaped_runs,
        .tables = try linebreak.LineBreakTables.init(tree.scratch.allocator()),
        .intrinsic_epoch = tree.intrinsic_epoch,
    };
    defer ctx.tables.deinit();

    const viewport = viewportRect(doc);
    tree.root.rect = viewport;
    const root_elem = tree.root.asElement();
    root_elem.padding_rect = viewport;
    root_elem.content_rect = viewport;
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
        .images = &tree.images,
        .decoration_fragments = &tree.decoration_fragments,
        .shaped_fragments = &tree.shaped_fragments,
        .shaped_runs = &tree.shaped_runs,
        .tables = linebreak.LineBreakTables.value(),
        .intrinsic_epoch = tree.intrinsic_epoch,
    };
    const containing = containingBlockRect(target) orelse viewportRect(doc);
    try layoutAbsolute(&ctx, target, containing);
    try layoutOutOfFlow(&ctx, target, target.paddingRect());
    clearNeedsLayoutSubtree(target);
    tree.invalidateOverflowBounds();
    tree.invalidateHitCache();
    // `layoutSubtree` intentionally keeps scratch alive for clean boxes, so
    // growth is bounded here instead: crossing the budget schedules the full
    // rebuild that resets both arenas on the next ensureLayout.
    tree.checkLayoutScratchBudget();
}

fn containingBlockRect(target: *const LayoutBox) ?Rect {
    var current = target.parent;
    while (current) |parent| {
        if (parent.kind() == .initial_containing_block) return parent.paddingRect();
        if (!parent.isText() and parent.styleConst().position != .static) return parent.paddingRect();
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
    images: *const box.BoxImageMap,
    decoration_fragments: *box.DecorationFragmentMap,
    shaped_fragments: *box.ShapedFragmentMap,
    shaped_runs: *std.ArrayListUnmanaged(text_engine.ShapedRun),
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

fn viewportRect(doc: *const dom.Document) Rect {
    if (doc.viewport.mode == .gui) {
        return .{ .w = doc.viewport.width, .h = doc.viewport.height };
    }
    return .{
        .w = Unit.fromUsize(doc.cols),
        .h = Unit.fromUsize(doc.rows),
    };
}

fn resolveDimension(dimension: ComputedDimension, base: ?Unit) ?Unit {
    return switch (dimension) {
        .auto => null,
        .cells => |value| value,
        .px => |value| value,
        .percent => |percent| if (base) |value| value.mulFloat(@as(f64, percent) / 100.0) else null,
    };
}

fn resolveDim(ctx: *const LayoutContext, dimension: ComputedDimension, base: ?Unit, axis: style_mod.Axis) ?Unit {
    return ctx.doc.viewport.resolveDimension(dimension, base, axis);
}

pub fn resolve(dimension: Dimension, base: Unit) ?Unit {
    return resolveDimension(ComputedDimension.fromDecl(dimension), base);
}

/// Stack-backed list that avoids scratch arena allocations for common small
/// flex containers, inline runs, and line-extent lists.
fn SmallList(comptime T: type, comptime inline_cap: usize) type {
    return struct {
        buf: [inline_cap]T = undefined,
        len: usize = 0,
        heap: std.ArrayList(T) = .empty,
        on_heap: bool = false,

        inline fn slice(self: *@This()) []T {
            return if (self.on_heap) self.heap.items else self.buf[0..self.len];
        }

        fn append(self: *@This(), allocator: std.mem.Allocator, value: T) !void {
            if (!self.on_heap) {
                if (self.len < inline_cap) {
                    self.buf[self.len] = value;
                    self.len += 1;
                    return;
                }
                try self.heap.ensureTotalCapacity(allocator, inline_cap * 2);
                self.heap.appendSliceAssumeCapacity(self.buf[0..self.len]);
                self.on_heap = true;
            }
            try self.heap.append(allocator, value);
        }

        fn clearRetainingCapacity(self: *@This()) void {
            self.len = 0;
            if (self.on_heap) self.heap.clearRetainingCapacity();
        }

        fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            if (self.on_heap) self.heap.deinit(allocator);
        }
    };
}

/// Clamps a content-box width by the style's min/max bounds. The minimum wins
/// when both resolve. `base == null` means percentages are unresolved, which is
/// the case during intrinsic measurement.
fn constrainContentWidthWithMetrics(style: *const Style, value: Unit, base: ?Unit, metrics: style_mod.ViewportMetrics) Unit {
    var width = value.max(Unit.zero);
    if (metrics.resolveDimension(style.maxWidth(), base, .horizontal)) |maximum| {
        width = width.min(maximum.max(Unit.zero));
    }
    if (metrics.resolveDimension(style.minWidth(), base, .horizontal)) |minimum| {
        width = width.max(minimum.max(Unit.zero));
    }
    return width;
}

fn resolveMargins(margin: style_mod.Margin) ResolvedMargins {
    return .{
        .top = if (margin.auto.top) Unit.zero else margin.top,
        .right = if (margin.auto.right) Unit.zero else margin.right,
        .bottom = if (margin.auto.bottom) Unit.zero else margin.bottom,
        .left = if (margin.auto.left) Unit.zero else margin.left,
        .top_auto = margin.auto.top,
        .right_auto = margin.auto.right,
        .bottom_auto = margin.auto.bottom,
        .left_auto = margin.auto.left,
    };
}

inline fn isOutOfFlow(style: *const Style) bool {
    return style.position == .absolute or style.position == .fixed;
}

inline fn isFlexContainer(style: *const Style) bool {
    return style.display == .flex or style.display == .inline_flex;
}

inline fn axisIsRow(style: *const Style) bool {
    return style.flex_direction == .row or style.flex_direction == .row_reverse;
}

inline fn axisIsReverse(style: *const Style) bool {
    return style.flex_direction == .row_reverse or
        style.flex_direction == .column_reverse;
}

inline fn mainGap(style: *const Style) Unit {
    return (if (axisIsRow(style)) style.gap.column else style.gap.row).max(Unit.zero);
}

inline fn crossGap(style: *const Style) Unit {
    return (if (axisIsRow(style)) style.gap.row else style.gap.column).max(Unit.zero);
}

fn clearLineEllipses(ctx: *LayoutContext, current: *LayoutBox) void {
    if (current.bits.has_line_ellipses) {
        _ = ctx.line_ellipses.remove(current);
        current.bits.has_line_ellipses = false;
    }
}

fn clearDecorationFragments(ctx: *LayoutContext, current: *LayoutBox) void {
    if (current.bits.has_decoration_fragments) {
        _ = ctx.decoration_fragments.remove(current);
        current.bits.has_decoration_fragments = false;
    }
}

fn setDecorationFragments(ctx: *LayoutContext, current: *LayoutBox, fragments: []box.TextFragment) !void {
    if (fragments.len == 0) {
        clearDecorationFragments(ctx, current);
        return;
    }
    try ctx.decoration_fragments.put(ctx.allocator, current, fragments);
    current.bits.has_decoration_fragments = true;
}

fn zeroBox(ctx: *LayoutContext, current: *LayoutBox) void {
    current.rect = .{};
    if (!current.isText()) {
        const elem = current.asElement();
        elem.padding_rect = .{};
        elem.content_rect = .{};
    }
    clearLineEllipses(ctx, current);
    clearDecorationFragments(ctx, current);
}

/// Intrinsic content size of a replaced box in terminal cells. A spinner is
/// one cell square. The kitty placeholder table addresses at most
/// `max_grid_index + 1` rows/columns, so a larger image is capped here instead
/// of repeating its last row/column diacritic and painting the wrong part of
/// the image.
const ImageCells = struct { width: usize, height: usize };

fn replacedCells(ctx: *const LayoutContext, current: *const LayoutBox) ?ImageCells {
    if (current.owner) |owner| if (owner.isSpinner()) return .{ .width = 1, .height = 1 };
    if (!current.bits.has_image) return null;
    const entry = ctx.images.get(current) orelse return null;
    const value = entry.image;
    const max_cells = image_mod.max_grid_index + 1;
    return .{
        .width = @min(@max(value.width, 1), max_cells),
        .height = @min(@max(value.height, 1), max_cells),
    };
}

fn replacedIntrinsicSize(ctx: *const LayoutContext, current: *const LayoutBox, cells: ImageCells) Size {
    if (ctx.doc.viewport.mode != .gui) {
        return .{
            .width = Unit.fromUsize(cells.width),
            .height = Unit.fromUsize(cells.height),
        };
    }
    if (current.owner) |owner| {
        if (owner.isSpinner()) {
            const metrics = ctx.doc.textEngine().fontMetrics(fontForBox(current));
            const h = metrics.line_height.max(ctx.doc.viewport.cell_height);
            const w = ctx.doc.viewport.cell_width.max(Unit.fromFloat(metrics.line_height.toFloat() * 0.7));
            return .{ .width = w, .height = h };
        }
    }
    if (ctx.images.get(current)) |entry| {
        // Sink-backed images already report intrinsic dimensions in logical
        // layout units (CSS pixels in GUI mode) without the terminal's Kitty
        // placeholder grid cap.
        if (entry.intrinsic) |intrinsic| {
            return .{
                .width = intrinsic.width.max(Unit.one),
                .height = intrinsic.height.max(Unit.one),
            };
        }
        return .{
            .width = ctx.doc.viewport.cell_width.mulUsize(@max(entry.image.width, 1)),
            .height = ctx.doc.viewport.cell_height.mulUsize(@max(entry.image.height, 1)),
        };
    }
    return .{
        .width = ctx.doc.viewport.cell_width.mulUsize(cells.width),
        .height = ctx.doc.viewport.cell_height.mulUsize(cells.height),
    };
}

fn scaledUnits(value: Unit, used: Unit, base: Unit) Unit {
    if (used.raw <= 0 or value.raw <= 0 or base.raw <= 0) return Unit.zero;
    const ratio = value.toFloat() * used.toFloat() / base.toFloat();
    return Unit.fromFloat(@max(1.0, ratio));
}

/// Scales one axis of a replaced box from its intrinsic ratio, rounding up to
/// whole cells. A zero used size stays zero, as CSS gives a zero-size replaced
/// box a zero other axis.
fn scaledCells(value: usize, used: Unit, base: usize) Unit {
    if (used.raw <= 0 or value == 0 or base == 0) return Unit.zero;
    const ratio = @as(f64, @floatFromInt(value)) * used.toFloat() / @as(f64, @floatFromInt(base));
    return Unit.fromFloat(@max(1, @ceil(ratio)));
}

const LeafList = SmallList(text_layout.Leaf, 8);

fn fontForBox(current: *const LayoutBox) text_engine.FontDesc {
    var cursor: ?*const LayoutBox = current;
    while (cursor) |b| : (cursor = b.parent) {
        if (!b.isText() and b.kind() != .anonymous_inline and b.kind() != .anonymous_flex_item) {
            return text_engine.FontDesc.fromComputed(b.styleConst());
        }
    }
    return .{};
}

fn prepareTextLeaf(ctx: *LayoutContext, current: *LayoutBox) text_layout.Leaf {
    // A flex/table probe may have run this box before. The authoritative
    // fragments are the ones the placing pass writes.
    const tb = current.asText();
    tb.text_fragments = &.{};
    clearLineEllipses(ctx, current);
    if (current.bits.has_shaped_fragments) {
        _ = ctx.shaped_fragments.remove(current);
        current.bits.has_shaped_fragments = false;
    }
    current.bits.has_text_layout = true;
    current.rect = .{};
    return .{ .text = .{
        .box = current,
        .data = tb.text,
        .text_style = current.textStyle(),
        .font = fontForBox(current),
    } };
}

fn appendTextLeaf(ctx: *LayoutContext, current: *LayoutBox, leaves: *LeafList) !void {
    try leaves.append(ctx.allocator, prepareTextLeaf(ctx, current));
}

fn measureAtomic(
    ctx: *LayoutContext,
    child: *LayoutBox,
    available_width: Unit,
    owner_height: ?Unit,
) LayoutError!text_layout.AtomicLeaf {
    const style = child.styleConst();
    const margin = resolveMargins(style.margin);
    const padding = style.padding.nonNegative();
    const border = style_mod.borderWidthsPtr(style);
    const extra_width = padding.horizontal().add(border.horizontal());
    const inner = available_width.sub(margin.horizontal()).sub(extra_width).max(Unit.zero);
    // Let layoutElement derive an auto width from a definite image height.
    // Forcing the intrinsic width here would also give the line the wrong advance.
    const content = if (child.isReplaced() and resolveDim(ctx, style.height(), owner_height, .vertical) != null)
        null
    else
        resolveDim(ctx, style.width(), available_width, .horizontal) orelse contentMaxWidth(ctx, child).min(inner).max(Unit.zero);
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

fn edgeWidth(style: *const style_mod.ComputedStyle, side: text_layout.EdgeSide) Unit {
    const margin = resolveMargins(style.margin);
    const padding = style.padding.nonNegative();
    const border = style_mod.borderWidthsPtr(style);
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
    var cursor = parent.firstChild();
    while (cursor) |child| : (cursor = child.next) {
        switch (child.kind()) {
            .text => try appendTextLeaf(ctx, child, leaves),
            .element, .anonymous_flex_item, .anonymous_inline => {
                const elem = child.asElement();
                const style = &elem.style;
                if (style.display == .none or style.display == .contents) {
                    zeroBox(ctx, child);
                    continue;
                }
                if (isOutOfFlow(style)) continue;
                // A replaced element is one atomic inline-level item: its
                // content does not break across lines. This includes the
                // `display: inline` initial value, where CSS replaces the box
                // rather than flattening its content.
                if (child.isReplaced()) {
                    const atomic = try measureAtomic(ctx, child, available_width, owner_height);
                    try leaves.append(ctx.allocator, .{ .atomic = atomic });
                    continue;
                }
                const inline_box = child.displayInline();
                if (inline_box) {
                    if (child.kind() == .element and style.display == .inline_) {
                        has_inline_element.* = true;
                    }
                    child.rect = .{};
                    elem.padding_rect = .{};
                    elem.content_rect = .{};
                    clearDecorationFragments(ctx, child);
                    child.bits.has_text_layout = false;
                    elem.inline_fragments = &.{};
                    clearLineEllipses(ctx, child);
                    const start_width = if (style.display == .inline_)
                        edgeWidth(style, .start)
                    else
                        Unit.zero;
                    if (start_width.raw > 0) {
                        try leaves.append(ctx.allocator, .{ .edge = .{
                            .box = child,
                            .margin = resolveMargins(style.margin).left,
                            .border = style_mod.borderWidthsPtr(style).left,
                            .padding = style.padding.nonNegative().left,
                            .side = .start,
                        } });
                    }
                    try collectInlineLeaves(ctx, child, available_width, owner_height, leaves, has_inline_element);
                    const end_width = if (style.display == .inline_)
                        edgeWidth(style, .end)
                    else
                        Unit.zero;
                    if (end_width.raw > 0) {
                        try leaves.append(ctx.allocator, .{ .edge = .{
                            .box = child,
                            .margin = resolveMargins(style.margin).right,
                            .border = style_mod.borderWidthsPtr(style).right,
                            .padding = style.padding.nonNegative().right,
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
    const tb = node_box.asText();
    const old = tb.text_fragments;
    const next = try ctx.allocator.alloc(box.TextFragment, old.len + 1);
    @memcpy(next[0..old.len], old);
    next[old.len] = fragment;
    tb.text_fragments = next;
}

fn addInlineFragment(ctx: *LayoutContext, node_box: *LayoutBox, fragment: box.InlineFragment) !void {
    const elem = node_box.asElement();
    const old = elem.inline_fragments;
    const next = try ctx.allocator.alloc(box.InlineFragment, old.len + 1);
    @memcpy(next[0..old.len], old);
    next[old.len] = fragment;
    elem.inline_fragments = next;
}

const InlineExtent = struct {
    box: *LayoutBox,
    min_x: Unit,
    max_x: Unit,
    min_y: Unit,
    max_y: Unit,
};

fn placeInlineFragments(ctx: *LayoutContext, run: *LayoutBox, wrapped: text_layout.Wrapped) !void {
    if (run.isText()) return;
    var extents = SmallList(InlineExtent, 16){};
    defer extents.deinit(ctx.allocator);

    for (wrapped.lines) |line| {
        extents.clearRetainingCapacity();
        // Segments arrive in strict left-to-right DFS order of `run`'s
        // children, so once a top-level child subtree finishes, no box inside
        // it can reappear on this line. Scoping deduplication to the active
        // top-level child avoids per-line hash maps on flat multi-span runs.
        var active_top_box: ?*LayoutBox = null;
        var active_top_start: usize = 0;

        for (line.segments) |segment| {
            if (segment.kind == .edge) continue;
            const left = segment.x;
            const right = segment.x.add(segment.width);
            const top = segment.y;
            const bottom = segment.y.add(segment.height);
            var top_child: ?*LayoutBox = null;
            var walk = segment.box.?.parent;
            while (walk) |cur| : (walk = cur.parent) {
                if (cur == run) break;
                top_child = cur;
            }
            const same_subtree = top_child != null and top_child == active_top_box;
            if (!same_subtree) {
                active_top_box = top_child;
                active_top_start = extents.slice().len;
            }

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
                    .h = segment.height,
                });
                if (current.kind() != .element or current.styleConst().display != .inline_) continue;
                var found = false;
                if (same_subtree) {
                    for (extents.slice()[active_top_start..]) |*extent| {
                        if (extent.box != current) continue;
                        extent.min_x = extent.min_x.min(left);
                        extent.max_x = extent.max_x.max(right);
                        extent.min_y = extent.min_y.min(top);
                        extent.max_y = extent.max_y.max(bottom);
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    try extents.append(ctx.allocator, .{
                        .box = current,
                        .min_x = left,
                        .max_x = right,
                        .min_y = top,
                        .max_y = bottom,
                    });
                }
            }
        }
        for (extents.slice()) |extent| {
            const elem = extent.box.asElement();
            const padding = elem.style.padding.nonNegative();
            const border = style_mod.borderWidthsPtr(&elem.style);
            const rect = Rect{
                .x = extent.min_x.sub(padding.left).sub(border.left),
                .y = extent.min_y.sub(padding.top).sub(border.top),
                .w = extent.max_x.sub(extent.min_x).max(Unit.zero).add(padding.horizontal()).add(border.horizontal()),
                .h = extent.max_y.sub(extent.min_y).max(Unit.zero).add(padding.vertical()).add(border.vertical()),
            };
            try addInlineFragment(ctx, extent.box, .{
                .x = rect.x,
                .y = rect.y,
                .w = rect.w,
                .h = rect.h,
            });
            extent.box.rect = Rect.unite(extent.box.rect, rect);
            elem.padding_rect = extent.box.rect.inset(border);
            elem.content_rect = elem.padding_rect.inset(padding);
        }
    }
}

/// Counts how many consecutive `.text` segments belong to `target` starting at
/// `(start_line, start_seg)`. Because each text leaf appears once in `leaves`
/// and lays out left-to-right, all fragments of one `TextLayoutBox` are
/// contiguous, allowing exact single-shot allocation with zero hash maps.
fn countContiguousTextSegments(wrapped: text_layout.Wrapped, start_line: usize, start_seg: usize, target: *LayoutBox) usize {
    var count: usize = 0;
    var li = start_line;
    var si = start_seg;
    while (li < wrapped.lines.len) : ({
        li += 1;
        si = 0;
    }) {
        const segs = wrapped.lines[li].segments;
        while (si < segs.len) : (si += 1) {
            const seg = segs[si];
            if (seg.kind != .text) continue;
            if (seg.box != target) return count;
            count += 1;
        }
    }
    return count;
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
        if (!container.isText()) {
            const cstyle = container.styleConst();
            if (cstyle.overflow != .visible and cstyle.text_overflow == .ellipsis) {
                const ellipses = try text_layout.lineEllipses(ctx.allocator, ctx.doc, wrapped, x, available_width);
                if (ellipses.len > 0) {
                    try ctx.line_ellipses.put(ctx.allocator, run, ellipses);
                    run.bits.has_line_ellipses = true;
                }
            }
        }
    }

    var text_column = Unit.zero;
    if (run.parent) |parent| {
        if (!parent.isText() and parent.styleConst().display == .list_item) if (ctx.list_markers.getPtr(parent)) |marker| {
            text_column = if (ctx.doc.viewport.mode == .gui)
                Unit.fromUsize(ctx.doc.measureText(marker.text))
            else
                marker.width;
            if (wrapped.lines.len > 0 and parent.firstChild() == run) {
                const first = wrapped.lines[0];
                marker.line_offset = first.y.add(first.text_top).sub(parent.contentRect().y);
            }
        };
    }

    var active_box: ?*LayoutBox = null;
    var active_slice: []box.TextFragment = &.{};
    var active_write: usize = 0;

    for (wrapped.lines, 0..) |line, line_idx| {
        for (line.segments, 0..) |segment, seg_idx| {
            switch (segment.kind) {
                .text => {
                    const frag = box.TextFragment{
                        .text = segment.text,
                        .text_column = text_column,
                        .x = segment.x,
                        .y = segment.y,
                        .width = segment.width,
                    };
                    text_column = if (ctx.doc.viewport.mode == .gui)
                        text_column.add(Unit.fromUsize(ctx.doc.measureText(segment.text)))
                    else
                        text_column.add(segment.advance);
                    const current = segment.box.?;
                    if (active_box == current and active_write < active_slice.len) {
                        active_slice[active_write] = frag;
                        active_write += 1;
                    } else if (current.asTextConst().text_fragments.len == 0) {
                        const count = countContiguousTextSegments(wrapped, line_idx, seg_idx, current);
                        const slice = try ctx.allocator.alloc(box.TextFragment, count);
                        slice[0] = frag;
                        current.asText().text_fragments = slice;
                        active_box = current;
                        active_slice = slice;
                        active_write = 1;
                    } else {
                        try addTextFragment(ctx, current, frag);
                        active_box = null;
                    }
                    current.rect = Rect.unite(current.rect, .{
                        .x = segment.x,
                        .y = segment.y,
                        .w = segment.width,
                        .h = segment.height,
                    });
                    if (ctx.doc.customTextEngine()) |engine| {
                        if (!engine.is_cell_based) {
                            const font = fontForBox(current);
                            const shaped = try engine.shapeFragment(ctx.allocator, font, segment.text);
                            const run_idx: u32 = @intCast(ctx.shaped_runs.items.len);
                            try ctx.shaped_runs.append(ctx.allocator, shaped);
                            const shape_entry = text_engine.FragmentShape{
                                .height = segment.height,
                                .baseline = shaped.metrics.ascent,
                                .shaped_run = run_idx,
                            };
                            const existing = ctx.shaped_fragments.get(current) orelse &.{};
                            const next_shapes = try ctx.allocator.alloc(text_engine.FragmentShape, existing.len + 1);
                            @memcpy(next_shapes[0..existing.len], existing);
                            next_shapes[existing.len] = shape_entry;
                            try ctx.shaped_fragments.put(ctx.allocator, current, next_shapes);
                            current.bits.has_shaped_fragments = true;
                        }
                    }
                },
                .atomic => {
                    const child = segment.box.?;
                    const style = child.styleConst();
                    const padding = style.padding.nonNegative();
                    const border = style_mod.borderWidthsPtr(style);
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

    if (!run.isText()) {
        run.rect = .{
            .x = x,
            .y = y,
            .w = if (wrapped.wrapped) available_width else wrapped.max_line_width,
            .h = wrapped.height,
        };
        const elem = run.asElement();
        elem.padding_rect = run.rect;
        elem.content_rect = run.rect;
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
    var leaves = LeafList{};
    defer leaves.deinit(ctx.allocator);
    var has_inline_element = false;
    try collectInlineLeaves(ctx, run, available_width, owner_height, &leaves, &has_inline_element);
    const leaf_slice = leaves.slice();
    if (leaf_slice.len == 0) {
        zeroBox(ctx, run);
        return Unit.zero;
    }
    const wrapped = try text_layout.layoutRun(.{
        .allocator = ctx.allocator,
        .doc = ctx.doc,
        .tables = &ctx.tables,
        .text_style = run.textStyle(),
        .text_align = run.styleConst().text_align,
        .max_width = available_width,
        .tab_size = ctx.doc.tab_size,
        .origin_x = x,
        .origin_y = y,
    }, leaf_slice);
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
    _ = owner_height;
    const single = [_]text_layout.Leaf{prepareTextLeaf(ctx, current)};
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
    }, &single);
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
    if (current.isText()) {
        return text_layout.maxContentWidthWithFont(
            ctx.doc,
            fontForBox(current),
            current.asTextConst().text,
            current.textStyle(),
            ctx.doc.tab_size,
        );
    }
    const elem = current.asElement();
    if (elem.max_content_epoch == ctx.intrinsic_epoch) return elem.max_content_width;
    const value = computeContentMaxWidth(ctx, current);
    elem.max_content_width = value;
    elem.max_content_epoch = ctx.intrinsic_epoch;
    return elem.max_content_width;
}

fn computeContentMaxWidth(ctx: *const LayoutContext, current: *const LayoutBox) Unit {
    const content = switch (current.kind()) {
        .initial_containing_block => return Unit.zero,
        .text => return text_layout.maxContentWidthWithFont(
            ctx.doc,
            fontForBox(current),
            current.asTextConst().text,
            current.textStyle(),
            ctx.doc.tab_size,
        ),
        .anonymous_inline => blk: {
            var total: Unit = Unit.zero;
            var cursor = current.firstChild();
            while (cursor) |child| : (cursor = child.next) {
                if (!contributesToFlow(child)) continue;
                total = total.add(outerMaxWidth(ctx, child));
            }
            break :blk total;
        },
        .element, .anonymous_flex_item => blk: {
            const style = current.styleConst();
            if (style.dims.resolveLength(.width, .horizontal, ctx.doc.viewport)) |w| {
                break :blk w;
            }
            // A definite height transfers through the intrinsic ratio even
            // when probing the width of an enclosing inline-block.
            if (replacedCells(ctx, current)) |cells| {
                const intrinsic = replacedIntrinsicSize(ctx, current, cells);
                if (style.dims.isAuto(.width)) {
                    if (style.dims.resolveLength(.height, .vertical, ctx.doc.viewport)) |h| {
                        break :blk if (ctx.doc.viewport.mode == .gui)
                            scaledUnits(intrinsic.width, h, intrinsic.height)
                        else
                            scaledCells(cells.width, h, cells.height);
                    }
                }
                break :blk intrinsic.width;
            }
            if (isFlexContainer(style)) {
                if (axisIsRow(style)) {
                    var total: Unit = Unit.zero;
                    var count: usize = 0;
                    var cursor = current.firstChild();
                    while (cursor) |child| : (cursor = child.next) {
                        if (!contributesToFlow(child)) continue;
                        if (count > 0) total = total.add(mainGap(style));
                        total = total.add(flexItemOuterWidth(ctx, child));
                        count += 1;
                    }
                    break :blk total;
                }
                var widest: Unit = Unit.zero;
                var cursor = current.firstChild();
                while (cursor) |child| : (cursor = child.next) {
                    if (!contributesToFlow(child)) continue;
                    widest = widest.max(outerMaxWidth(ctx, child));
                }
                break :blk widest;
            }
            // A block container's inline formatting context is one
            // unbreakable max-content run; block-level children end the run.
            var widest: Unit = Unit.zero;
            var inline_total: Unit = Unit.zero;
            var cursor = current.firstChild();
            while (cursor) |child| : (cursor = child.next) {
                if (!contributesToFlow(child)) continue;
                const is_inline_child = child.kind() == .text or child.kind() == .anonymous_inline or
                    child.styleConst().display == .inline_ or child.styleConst().display == .inline_block or
                    child.styleConst().display == .inline_flex;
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
    return switch (current.kind()) {
        .element, .anonymous_flex_item => constrainContentWidthWithMetrics(current.styleConst(), content, null, ctx.doc.viewport),
        else => content,
    };
}

fn contributesToFlow(current: *const LayoutBox) bool {
    if (current.isText()) return true;
    const style = current.styleConst();
    return style.display != .none and
        style.display != .contents and
        !isOutOfFlow(style);
}

/// Border-box plus margin width, used for intrinsic flex and block sizing.
fn outerMaxWidth(ctx: *const LayoutContext, current: *LayoutBox) Unit {
    switch (current.kind()) {
        .initial_containing_block => return Unit.zero,
        .text => return contentMaxWidth(ctx, current),
        .anonymous_inline => return contentMaxWidth(ctx, current),
        .element, .anonymous_flex_item => {
            const style = current.styleConst();
            const padding = style.padding.nonNegative();
            const border = style_mod.borderWidthsPtr(style);
            const margin = resolveMargins(style.margin);
            return contentMaxWidth(ctx, current).add(padding.horizontal()).add(border.horizontal()).add(margin.horizontal());
        },
    }
}

/// Max-content outer width of a flex item, honouring a cell-valued
/// `flex_basis` the same way the flex pass does.
fn flexItemOuterWidth(ctx: *const LayoutContext, current: *LayoutBox) Unit {
    const style = current.styleConst();
    const padding = style.padding.nonNegative();
    const border = style_mod.borderWidthsPtr(style);
    const margin = resolveMargins(style.margin);
    const content = switch (style.flexBasis()) {
        .cells => |value| constrainContentWidthWithMetrics(style, ctx.doc.viewport.resolveLengthUnit(value, .cells, .horizontal), null, ctx.doc.viewport),
        .px => |value| constrainContentWidthWithMetrics(style, ctx.doc.viewport.resolveLengthUnit(value, .px, .horizontal), null, ctx.doc.viewport),
        else => contentMaxWidth(ctx, current),
    };
    return content.add(padding.horizontal()).add(border.horizontal()).add(margin.horizontal());
}

/// Content width that a block-level box would use for auto-margin centering.
/// Returns null when the box has no definite or max-clamped width (plain
/// `width:auto` fills the containing block, so auto margins resolve to zero).
fn blockMarginedContentWidth(
    style: *const Style,
    owner_width: Unit,
    margin: ResolvedMargins,
    extra_width: Unit,
    metrics: style_mod.ViewportMetrics,
) ?Unit {
    if (metrics.resolveDimension(style.width(), owner_width, .horizontal)) |width| {
        return constrainContentWidthWithMetrics(style, width, owner_width, metrics);
    }
    if (metrics.resolveDimension(style.maxWidth(), owner_width, .horizontal) != null) {
        const inner = owner_width.sub(margin.horizontal()).sub(extra_width).max(Unit.zero);
        return constrainContentWidthWithMetrics(style, inner, owner_width, metrics);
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
    var cursor = parent.firstChild();
    while (cursor) |child| : (cursor = child.next) {
        switch (child.kind()) {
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
            .anonymous_inline => {
                const cstyle = child.styleConst();
                if (cstyle.display == .none or cstyle.display == .contents) {
                    zeroBox(ctx, child);
                    continue;
                }
                if (isOutOfFlow(cstyle)) continue;
                block_y = block_y.add(try layoutInlineRun(
                    ctx,
                    child,
                    content.x,
                    block_y,
                    content.w,
                    owner_height,
                ));
            },
            .element, .anonymous_flex_item => {
                const cstyle = child.styleConst();
                if (cstyle.display == .none or cstyle.display == .contents) {
                    zeroBox(ctx, child);
                    continue;
                }
                if (isOutOfFlow(cstyle)) continue;
                const margin = resolveMargins(cstyle.margin);
                const padding = cstyle.padding.nonNegative();
                const border = style_mod.borderWidthsPtr(cstyle);

                var auto_offset: Unit = Unit.zero;
                if (margin.left_auto or margin.right_auto) {
                    if (blockMarginedContentWidth(
                        cstyle,
                        content.w,
                        margin,
                        padding.horizontal().add(border.horizontal()),
                        ctx.doc.viewport,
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

                const relative_x = if (cstyle.position == .relative)
                    resolveDim(ctx, cstyle.left(), content.w, .horizontal) orelse Unit.zero
                else
                    Unit.zero;
                const relative_y = if (cstyle.position == .relative)
                    resolveDim(
                        ctx,
                        cstyle.top(),
                        owner_height orelse content.h,
                        .vertical,
                    ) orelse Unit.zero
                else
                    Unit.zero;
                const origin_y = block_y.add(margin.top);
                const size = try layoutElement(
                    ctx,
                    child,
                    content.x.add(margin.left).add(auto_offset).add(relative_x).add(cstyle.translate_x),
                    origin_y.add(relative_y).add(cstyle.translate_y),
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
    const elem = current.asElement();
    const style = &elem.style;
    if (style.display == .none or style.display == .contents) {
        zeroBox(ctx, current);
        return .{};
    }

    const margin = resolveMargins(style.margin);
    const padding = style.padding.nonNegative();
    const border = style_mod.borderWidthsPtr(style);
    const extra_width = padding.horizontal().add(border.horizontal());
    const extra_height = padding.vertical().add(border.vertical());

    const replaced = replacedCells(ctx, current);
    const replaced_intrinsic: ?Size = if (replaced) |cells| replacedIntrinsicSize(ctx, current, cells) else null;
    var content_width: Unit = Unit.zero;
    // True when neither the caller nor the style fixed the width, so a replaced
    // element falls back to its intrinsic width or its intrinsic ratio.
    var width_auto = false;
    if (forced.width) |width| {
        content_width = width.max(Unit.zero);
    } else if (resolveDim(ctx, style.width(), constraints.owner_width, .horizontal)) |width| {
        content_width = width.max(Unit.zero);
    } else if (replaced_intrinsic) |intrinsic| {
        // A replaced element with `width: auto` uses its intrinsic width; it
        // does not fill a definite containing block.
        content_width = intrinsic.width;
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
    if (replaced == null) {
        content_width = constrainContentWidthWithMetrics(style, content_width, constraints.owner_width, ctx.doc.viewport);
    }

    var content_height: Unit = Unit.zero;
    var height_auto = false;
    if (forced.height) |height| {
        content_height = height.max(Unit.zero);
    } else if (resolveDim(ctx, style.height(), constraints.owner_height, .vertical)) |height| {
        content_height = height.max(Unit.zero);
    } else if (replaced_intrinsic) |intrinsic| {
        // Replaced content keeps its intrinsic height instead of filling a
        // definite containing block; an auto height is resolved from the used
        // width below.
        content_height = intrinsic.height;
        height_auto = true;
    } else switch (constraints.height_sizing) {
        .definite => {
            content_height = constraints.height.sub(margin.vertical()).sub(extra_height).max(Unit.zero);
        },
        .shrink_to_fit, .indefinite => height_auto = true,
    }

    if (replaced) |cells| {
        const intrinsic = replaced_intrinsic.?;
        if (width_auto and !height_auto) {
            // `height` is definite and `width` is auto: derive the width from
            // the intrinsic ratio.
            content_width = if (ctx.doc.viewport.mode == .gui)
                scaledUnits(intrinsic.width, content_height, intrinsic.height)
            else
                scaledCells(cells.width, content_height, cells.height);
        }
        content_width = constrainContentWidthWithMetrics(style, content_width, constraints.owner_width, ctx.doc.viewport);
        if (height_auto) {
            // `width` is now the used content width (possibly constrained by
            // the caller, `min_width`/`max_width` or a shrink-to-fit line).
            if (ctx.doc.viewport.mode == .gui) {
                content_height = if (content_width.raw == intrinsic.width.raw)
                    intrinsic.height
                else
                    scaledUnits(intrinsic.height, content_width, intrinsic.width);
            } else {
                content_height = scaledCells(cells.height, content_width, cells.width);
            }
            height_auto = false;
        }
    }

    current.rect = .{
        .x = x,
        .y = y,
        .w = content_width.add(extra_width),
        .h = content_height.add(extra_height),
    };
    elem.padding_rect = current.rect.inset(border);
    elem.content_rect = elem.padding_rect.inset(padding);

    if (style.display == .list_item) {
        if (ctx.list_markers.getPtr(current)) |marker| marker.line_offset = Unit.zero;
    }
    if (style.display == .table) {
        if (ctx.doc.viewport.mode == .gui) {
            const grid = try table.Grid.solve(ctx.allocator, ctx.doc, current, content_width.snap(), !style.dims.isAuto(.width) or forced.width != null);
            const table_size = try layoutTableGui(ctx, current, grid, content_width);
            if (style.dims.isAuto(.width) and forced.width == null) {
                content_width = table_size.width;
                current.rect.w = content_width.add(extra_width);
                elem.padding_rect = current.rect.inset(border);
                elem.content_rect = elem.padding_rect.inset(padding);
            }
            if (height_auto) content_height = table_size.height;
        } else {
            const grid = try table.Grid.solve(ctx.allocator, ctx.doc, current, content_width.snap(), !style.dims.isAuto(.width) or forced.width != null);
            if (style.dims.isAuto(.width) and forced.width == null) {
                content_width = Unit.fromUsize(grid.width);
                current.rect.w = content_width.add(extra_width);
                elem.padding_rect = current.rect.inset(border);
                elem.content_rect = elem.padding_rect.inset(padding);
            }
            const used_height = try layoutTable(ctx, current, grid, null);
            if (height_auto) content_height = used_height;
        }
    } else if (style.display == .table_row and current.owner != null and current.owner.?.tableRow() != null) {
        const fragment = current.owner.?.tableRow().?;
        const grid = try table.Grid.single(ctx.allocator, current, fragment);
        const used_height = try layoutTable(ctx, current, grid, fragment);
        if (height_auto) content_height = used_height;
    } else if (isFlexContainer(style)) {
        const used_height = try layoutFlex(
            ctx,
            current,
            elem.content_rect,
            if (!height_auto) content_height else null,
        );
        if (height_auto) content_height = used_height;
    } else {
        const used_height = try layoutBlockChildren(
            ctx,
            current,
            elem.content_rect,
            if (!height_auto) content_height else null,
        );
        if (height_auto) content_height = used_height;
    }

    if (height_auto) {
        // Even an empty item has the line occupied by its outside marker.
        if (style.display == .list_item) content_height = content_height.max(Unit.one);
        current.rect.h = content_height.add(extra_height);
        elem.padding_rect = current.rect.inset(border);
        elem.content_rect = elem.padding_rect.inset(padding);
    }

    if (current.owner) |node| {
        if (node.isTag(.blockquote) or node.summaryOwner() != null) {
            const quote = node.isTag(.blockquote);
            if (ctx.doc.viewport.mode == .gui) {
                if (quote) {
                    // GUI blockquotes paint a crisp vector accent bar in `DisplayListRecorder`.
                    clearDecorationFragments(ctx, current);
                } else {
                    const glyph = std.mem.trimEnd(u8, dom.disclosure(node.summaryOwner().?.getAttribute("open") != null), " ");
                    const fragments = try ctx.allocator.alloc(box.TextFragment, 1);
                    fragments[0] = .{
                        .text = glyph,
                        .x = elem.padding_rect.x,
                        .y = elem.content_rect.y,
                        .width = ctx.doc.viewport.cell_width,
                    };
                    try setDecorationFragments(ctx, current, fragments);
                }
            } else {
                const count = if (quote) content_height.snap() else @min(1, content_height.snap());
                const glyph = std.mem.trimEnd(u8, if (quote) dom.quote_prefix else dom.disclosure(node.summaryOwner().?.getAttribute("open") != null), " ");
                const fragments = try ctx.allocator.alloc(box.TextFragment, count);
                for (fragments, 0..) |*fragment, i| fragment.* = .{
                    .text = glyph,
                    .x = elem.padding_rect.x,
                    .y = elem.content_rect.y.add(Unit.fromUsize(i)),
                    .width = Unit.one,
                };
                try setDecorationFragments(ctx, current, fragments);
            }
        }
    }
    return .{ .width = content_width.add(extra_width), .height = content_height.add(extra_height) };
}

fn setTableRect(current: *LayoutBox, rect: Rect) void {
    current.rect = rect;
    const elem = current.asElement();
    elem.padding_rect = rect;
    elem.content_rect = rect;
}

fn layoutTable(ctx: *LayoutContext, current: *LayoutBox, grid: table.Grid, fragment: ?dom.TableRow) LayoutError!Unit {
    clearDecorationFragments(ctx, current);
    const origin = current.contentRect();
    const width = Unit.fromUsize(grid.width);
    if (fragment) |piece| switch (piece.kind) {
        .top, .middle, .bottom => {
            const line = try grid.rule(ctx.allocator, switch (piece.kind) {
                .top => .top,
                .middle => .middle,
                else => .bottom,
            });
            const frags = try ctx.allocator.dupe(box.TextFragment, &.{.{ .x = origin.x, .y = origin.y, .width = width, .text = line }});
            try setDecorationFragments(ctx, current, frags);
            return Unit.one;
        },
        else => {},
    };
    if (grid.rows.len == 0) return Unit.zero;
    var y = origin.y;
    var borders: std.ArrayList(box.TextFragment) = .empty;
    var group_cursor = current.firstChild();
    while (group_cursor) |group| : (group_cursor = group.next) {
        if (!group.isText() and group.styleConst().display == .table_row_group) setTableRect(group, .{});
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
            const cell_elem = cell.asElement();
            cell_elem.padding_rect.h = height;
            cell_elem.content_rect.h = height;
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
    try setDecorationFragments(ctx, current, borders.items);
    return y.sub(origin.y);
}

fn layoutTableGui(ctx: *LayoutContext, current: *LayoutBox, grid: table.Grid, available_width: Unit) LayoutError!Size {
    clearDecorationFragments(ctx, current);
    const origin = current.contentRect();
    if (grid.rows.len == 0 or grid.widths.len == 0) return .{ .width = Unit.zero, .height = Unit.zero };

    const pad_x = Unit.fromFloat(14.0);
    const pad_y = Unit.fromFloat(8.0);
    const min_col_w = Unit.fromFloat(44.0);

    var col_widths = try ctx.allocator.alloc(Unit, grid.widths.len);
    var total_w = Unit.zero;
    for (grid.widths, 0..) |w, i| {
        // `table.Grid.solve` already measures `widths` in logical pixels in GUI mode.
        const inner = Unit.fromUsize(w).max(min_col_w);
        col_widths[i] = inner.add(pad_x).add(pad_x);
        total_w = total_w.add(col_widths[i]);
    }
    if (available_width.raw > 0 and total_w.raw > available_width.raw) {
        const scale = available_width.toFloat() / total_w.toFloat();
        total_w = Unit.zero;
        for (col_widths) |*cw| {
            cw.* = Unit.fromFloat(@max(24.0, cw.toFloat() * scale));
            total_w = total_w.add(cw.*);
        }
    }

    var group_cursor = current.firstChild();
    while (group_cursor) |group| : (group_cursor = group.next) {
        if (!group.isText() and group.styleConst().display == .table_row_group) setTableRect(group, .{});
    }

    var y = origin.y;
    for (grid.rows) |row| {
        var row_inner_h = ctx.doc.viewport.cell_height;
        var x = origin.x;
        const count = @min(col_widths.len, row.cells.len);
        for (col_widths[0..count], row.cells[0..count]) |col_w, cell| {
            const inner_w = Unit{ .raw = @max(Unit.fromFloat(16.0).raw, col_w.raw - pad_x.raw * 2) };
            const size = try layoutElement(
                ctx,
                cell,
                x.add(pad_x),
                y.add(pad_y),
                .{ .width = inner_w, .owner_width = inner_w, .width_sizing = .definite },
                .{ .width = inner_w },
            );
            row_inner_h = row_inner_h.max(size.height);
            x = x.add(col_w);
        }
        const row_h = row_inner_h.add(pad_y).add(pad_y);
        var cx = origin.x;
        for (col_widths[0..count], row.cells[0..count]) |col_w, cell| {
            cell.rect = .{ .x = cx, .y = y, .w = col_w, .h = row_h };
            const cell_elem = cell.asElement();
            cell_elem.padding_rect = cell.rect;
            cell_elem.content_rect = .{
                .x = cx.add(pad_x),
                .y = y.add(pad_y),
                .w = Unit{ .raw = @max(0, col_w.raw - pad_x.raw * 2) },
                .h = row_inner_h,
            };
            cx = cx.add(col_w);
        }
        setTableRect(row.node, .{ .x = origin.x, .y = y, .w = total_w, .h = row_h });
        if (row.group) |group| setTableRect(group, Rect.unite(group.rect, row.node.rect));
        y = y.add(row_h);
    }
    return .{ .width = total_w, .height = y.sub(origin.y) };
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
    /// True when Pass 2 (or Pass 1 reuse) laid out `box` at (0, 0) so Pass 3
    /// can translate in place when final dimensions match.
    laid_out_pass2: bool = false,
    /// True when Pass 2 laid out `box` via a fresh Pass 2 call (not reused from Pass 1).
    pass2_fresh: bool = false,

    fn extraMain(self: *const FlexItem, row: bool) Unit {
        return if (row) self.extra_width else self.extra_height;
    }

    fn extraCross(self: *const FlexItem, row: bool) Unit {
        return if (row) self.extra_height else self.extra_width;
    }

    fn baseFactor(self: *const FlexItem, growing: bool) f64 {
        const style = self.box.styleConst();
        if (growing) return @max(0, style.flex_grow);
        return @as(f64, @max(0, style.flex_shrink)) * self.base_main.toFloat();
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

fn resolvedAlign(container: *const Style, item: *const Style) style_mod.AlignItems {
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
    switch (current.kind()) {
        .text => return Unit.zero,
        .anonymous_inline => {
            var cursor = current.firstChild();
            while (cursor) |child| : (cursor = child.next) {
                if (!child.isText()) {
                    const style = child.styleConst();
                    if (style.display == .none or
                        style.display == .contents or
                        isOutOfFlow(style)) continue;
                }
                return child.rect.y.sub(current.rect.y).add(firstBaseline(child));
            }
            return Unit.zero;
        },
        .element, .anonymous_flex_item, .initial_containing_block => {
            // The baseline of an inline replaced box is its bottom edge, so
            // surrounding text sits on the image's last row.
            if (current.isReplaced()) return current.rect.h;
            const style = current.styleConst();
            const border = style_mod.borderWidthsPtr(style);
            const padding = style.padding.nonNegative();
            var cursor = current.firstChild();
            while (cursor) |child| : (cursor = child.next) {
                if (!child.isText()) {
                    const cstyle = child.styleConst();
                    if (cstyle.display == .none or
                        cstyle.display == .contents or
                        isOutOfFlow(cstyle)) continue;
                }
                return child.rect.y.sub(current.rect.y).add(firstBaseline(child));
            }
            return border.top.add(padding.top);
        },
    }
}

fn itemCrossDefined(style: *const Style, row: bool, cross_owner: ?Unit) bool {
    const dimension = if (row) style.height() else style.width();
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
    var cursor = current.firstChild();
    while (cursor) |child| : (cursor = child.next) {
        if (child.isText()) continue;
        const style = child.styleConst();
        if (style.display == .none or isOutOfFlow(style)) continue;
        if (style.dims.isPercent(.height) or style.dims.isPercent(.flex_basis) or
            (style.position == .relative and style.dims.isPercent(.top)))
        {
            return true;
        }
        if (style.dims.isAuto(.height) and hasPercentHeightDescendant(child)) return true;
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
    const style = container.styleConst();
    const row = axisIsRow(style);
    const main_reverse = axisIsReverse(style);
    const cross_reverse = style.flex_wrap == .wrap_reverse;
    const wrap = style.flex_wrap != .nowrap;
    const allocator = ctx.allocator;
    const main_gap_value = mainGap(style);
    const cross_gap_value = crossGap(style);
    const inner_main_defined: ?Unit = if (row) content.w else height_defined;

    var items_list = SmallList(FlexItem, 8){};
    defer items_list.deinit(allocator);
    var child_cursor = container.firstChild();
    while (child_cursor) |child| : (child_cursor = child.next) {
        const cstyle = child.styleConst();
        if (cstyle.display == .none or cstyle.display == .contents) {
            zeroBox(ctx, child);
            continue;
        }
        if (isOutOfFlow(cstyle)) continue;

        const margin = resolveMargins(cstyle.margin);
        const padding = cstyle.padding.nonNegative();
        const border = style_mod.borderWidthsPtr(cstyle);
        const extra_width = padding.horizontal().add(border.horizontal());
        const extra_height = padding.vertical().add(border.vertical());
        const item_align = resolvedAlign(style, cstyle);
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
            const minimum = resolveDim(ctx, cstyle.minWidth(), content.w, .horizontal) orelse Unit.zero;
            const maximum = resolveDim(ctx, cstyle.maxWidth(), content.w, .horizontal) orelse
                Unit.max_val;
            item.main_min = extra_width.add(minimum.max(Unit.zero));
            item.main_max = extra_width.add(maximum.max(Unit.zero));
        }

        const extra_main = if (row) extra_width else extra_height;
        const main_axis: style_mod.Axis = if (row) .horizontal else .vertical;
        const basis_dimension = resolveDim(ctx, cstyle.flexBasis(), main_owner, main_axis);
        const main_dimension = resolveDim(
            ctx,
            if (row) cstyle.width() else cstyle.height(),
            main_owner,
            main_axis,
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
            const cross_content = if (resolveDim(ctx, cstyle.width(), content.w, .horizontal)) |width|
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
            if (!child.isReplaced()) {
                item.laid_out_pass1 = true;
                item.pass1_height = child.contentRect().h;
            }
        }

        try items_list.append(allocator, item);
    }

    const items = items_list.slice();
    if (items.len == 0) {
        return if (row) Unit.zero else height_defined orelse Unit.zero;
    }

    var lines_list = SmallList(FlexLine, 4){};
    defer lines_list.deinit(allocator);
    var index: usize = 0;
    while (index < items.len) {
        var line = FlexLine{ .start = index, .count = 0 };
        var consumed: Unit = Unit.zero;
        while (index < items.len) {
            const item = &items[index];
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
        try lines_list.append(allocator, line);
    }
    const lines = lines_list.slice();

    for (lines) |*line| {
        const slice = items[line.start .. line.start + line.count];
        resolveFlexibleLengths(slice, inner_main_defined, main_gap_value, row);
        var total: Unit = Unit.zero;
        for (slice, 0..) |item, i| {
            if (i > 0) total = total.add(main_gap_value);
            total = total.add(item.target_main).add(item.margin.main(row));
        }
        line.main = total;
    }

    // Measure every item at its resolved main size; skip Pass 2 layout when
    // the item's cross size is already predetermined (definite cross dimension
    // or stretched on a single-line container) and baseline is not needed, so
    // Pass 3 lays it out once directly at its placed origin.
    const single_line_cross = !wrap and (if (row) height_defined != null else true);
    const cross_owner: ?Unit = if (row) height_defined else content.w;
    for (lines) |*line| {
        var widest: Unit = Unit.zero;
        for (items[line.start .. line.start + line.count]) |*item| {
            const item_style = item.box.styleConst();
            const needs_baseline = row and !cross_reverse and item.item_align == .baseline;
            const content_main = if (row)
                item.target_main.sub(item.extra_width).max(Unit.zero)
            else
                item.target_main.sub(item.extra_height).max(Unit.zero);

            const predetermined_cross: ?Unit = if (!needs_baseline and !item.box.isReplaced()) blk: {
                if (row) {
                    if (resolveDim(ctx, item_style.height(), height_defined, .vertical)) |h| {
                        break :blk h.max(Unit.zero);
                    }
                    if (single_line_cross and item.item_align == .stretch and
                        !item.margin.crossLeadAuto(row) and !item.margin.crossTrailAuto(row))
                    {
                        break :blk Unit.zero; // unused: Pass 3 stretches to line_cross_total
                    }
                } else {
                    if (resolveDim(ctx, item_style.width(), content.w, .horizontal)) |w| {
                        if (item_style.display != .table) {
                            break :blk constrainContentWidthWithMetrics(item_style, w.max(Unit.zero), content.w, ctx.doc.viewport);
                        }
                    } else if (single_line_cross and item.item_align == .stretch and
                        !item.margin.crossLeadAuto(row) and !item.margin.crossTrailAuto(row))
                    {
                        break :blk Unit.zero; // unused: Pass 3 stretches to line_cross_total
                    }
                }
                break :blk null;
            } else null;

            if (predetermined_cross) |known_cross| {
                item.content_cross = known_cross;
                item.laid_out_pass2 = false;
                if (!single_line_cross) {
                    const outer_cross = known_cross.add(item.extraCross(row)).add(item.margin.cross(row));
                    widest = widest.max(outer_cross);
                }
                continue;
            }

            const reused_pass1 = !row and item.laid_out_pass1 and content_main.raw == item.pass1_height.raw;
            const size: Size = if (reused_pass1)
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
            item.laid_out_pass2 = true;
            item.pass2_fresh = !reused_pass1;
            item.content_cross = if (row)
                size.height.sub(item.extra_height).max(Unit.zero)
            else
                size.width.sub(item.extra_width).max(Unit.zero);
            if (needs_baseline) {
                item.baseline = firstBaseline(item.box);
            }
            if (!single_line_cross) {
                const outer_cross = if (row)
                    size.height.add(item.margin.vertical())
                else
                    size.width.add(item.margin.horizontal());
                widest = widest.max(outer_cross);
            }
        }
        line.cross = if (single_line_cross)
            (if (row) height_defined.? else content.w)
        else
            widest;
    }

    var total_cross: Unit = Unit.zero;
    for (lines, 0..) |line, i| {
        if (i > 0) total_cross = total_cross.add(cross_gap_value);
        total_cross = total_cross.add(line.cross);
    }
    const used_height: Unit = height_defined orelse if (row)
        total_cross
    else
        lines[0].main;
    const resolved_cross: Unit = if (row) used_height else content.w;
    const resolved_main: Unit = if (row) content.w else used_height;

    const free_cross = resolved_cross.sub(total_cross);
    // Cross sizes after align-content's stretch is known.
    for (lines, 0..) |*line, i| {
        line.extra = if (lines.len > 1 and style.align_content == .stretch and free_cross.raw > 0)
            distributionShare(free_cross, i, lines.len)
        else
            Unit.zero;
        const line_cross_total = line.cross.add(line.extra);
        for (items[line.start .. line.start + line.count]) |*item| {
            const item_style = item.box.styleConst();
            const cross_defined = itemCrossDefined(item_style, row, cross_owner);
            const stretch = item.item_align == .stretch and !cross_defined and
                !item.margin.crossLeadAuto(row) and !item.margin.crossTrailAuto(row);
            var content_cross = if (stretch)
                line_cross_total.sub(item.margin.cross(row)).sub(item.extraCross(row)).max(Unit.zero)
            else
                item.content_cross;
            // Width is the cross axis in a column container, so its bounds
            // clamp both stretched and measured cross sizes.
            if (!row) {
                content_cross = constrainContentWidthWithMetrics(
                    item_style,
                    content_cross,
                    content.w,
                    ctx.doc.viewport,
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

    for (lines) |*line| {
        var content_main: Unit = Unit.zero;
        for (items[line.start .. line.start + line.count]) |item| {
            content_main = content_main.add(item.target_main).add(item.margin.main(row));
        }
        if (line.count > 1) {
            content_main = content_main.add(main_gap_value.mulUsize(line.count - 1));
        }
        const free = resolved_main.sub(content_main);

        var auto_count: usize = 0;
        for (items[line.start .. line.start + line.count]) |item| {
            if (item.margin.mainLeadAuto(row)) auto_count += 1;
            if (item.margin.mainTrailAuto(row)) auto_count += 1;
        }

        const auto_margins = auto_count > 0 and free.raw > 0;
        var auto_index: usize = 0;
        var cursor = Unit.zero;
        for (items[line.start .. line.start + line.count], 0..) |*item, i| {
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
    for (lines, 0..) |*line, line_index| {
        const line_cross_total = line.cross.add(line.extra);
        const alignment: style_mod.JustifyContent = switch (style.align_content) {
            .stretch, .flex_start => .flex_start,
            .flex_end => .flex_end,
            .center => .center,
            .space_between => .space_between,
            .space_around => .space_around,
            .space_evenly => .space_evenly,
        };
        const placed = logical_cross.add(if (lines.len > 1)
            distributionOffset(alignment, free_cross, line_index, lines.len)
        else
            Unit.zero);
        line.cross_start = if (cross_reverse)
            cross_end.sub(placed).sub(line_cross_total)
        else
            cross_start.add(placed);

        var max_baseline: Unit = Unit.zero;
        var has_baseline = false;
        if (row and !cross_reverse) {
            for (items[line.start .. line.start + line.count]) |item| {
                if (item.item_align != .baseline) continue;
                has_baseline = true;
                max_baseline = max_baseline.max(item.margin.crossLead(row).add(item.baseline));
            }
        }

        for (items[line.start .. line.start + line.count]) |*item| {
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
    for (lines) |line| {
        for (items[line.start .. line.start + line.count]) |item| {
            const content_width = if (row)
                item.target_main.sub(item.extra_width).max(Unit.zero)
            else
                item.final_cross.sub(item.extra_width).max(Unit.zero);
            const content_height = if (row)
                item.final_cross.sub(item.extra_height).max(Unit.zero)
            else
                item.target_main.sub(item.extra_height).max(Unit.zero);

            const item_style = item.box.styleConst();
            const relative_x = resolveDim(ctx, item_style.left(), content.w, .horizontal) orelse Unit.zero;
            const relative_y = resolveDim(ctx, item_style.top(), used_height, .vertical) orelse Unit.zero;

            const origin_x = (if (row) item.main_pos else line.cross_start.add(item.cross_rel)).add(relative_x).add(item_style.translate_x);
            const origin_y = (if (row) line.cross_start.add(item.cross_rel) else item.main_pos).add(relative_y).add(item_style.translate_y);

            const item_content_rect = item.box.contentRect();
            const can_reuse = item.laid_out_pass2 and
                item_content_rect.w.raw == content_width.raw and
                item_content_rect.h.raw == content_height.raw and
                ((!row and item.pass2_fresh) or
                    resolveDim(ctx, item_style.height(), height_defined, .vertical) != null or
                    !hasPercentHeightDescendant(item.box));
            if (can_reuse) {
                box.shiftBox(
                    item.box,
                    ctx.line_ellipses,
                    ctx.decoration_fragments,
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
    const style = current.styleConst();
    const margin = resolveMargins(style.margin);
    const left = resolveDim(ctx, style.left(), containing.w, .horizontal) orelse Unit.zero;
    const top = resolveDim(ctx, style.top(), containing.h, .vertical) orelse Unit.zero;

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
    if (!parent.bits.has_out_of_flow_descendant) return;
    var cursor = parent.firstChild();
    while (cursor) |child| : (cursor = child.next) {
        if (child.isText()) continue;
        const style = child.styleConst();
        if (style.display == .none or style.display == .contents) continue;
        if (isOutOfFlow(style)) {
            try layoutAbsolute(ctx, child, containing);
            if (child.bits.has_out_of_flow_descendant) {
                try layoutOutOfFlow(ctx, child, child.paddingRect());
            }
        } else if (child.bits.has_out_of_flow_descendant) {
            const child_containing = if (style.position != .static)
                child.paddingRect()
            else
                containing;
            try layoutOutOfFlow(ctx, child, child_containing);
        }
    }
}

fn clearNeedsLayoutSubtree(current: *LayoutBox) void {
    current.setNeedsLayout(false);
    var cursor = current.firstChild();
    while (cursor) |child| : (cursor = child.next) clearNeedsLayoutSubtree(child);
}
