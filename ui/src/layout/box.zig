//! The derived layout box tree.
//!
//! Layout never walks the DOM. It walks this tree, which is built from the DOM
//! and its authored `Style` declarations. Class declarations come from the
//! document's array-backed stylesheet and are resolved against the parent's
//! computed style during derivation. The shape follows WebKit's
//! LayoutFormattingContext box tree (`Layout::InitialContainingBlock`,
//! `Layout::ElementBox`, `Layout::InlineTextBox`) and TermDOM's box derivation:
//!
//! - one viewport root with no DOM owner,
//! - one principal box per element that generates a box (`ElementLayoutBox`),
//! - anonymous inline boxes for contiguous inline content (`ElementLayoutBox`),
//! - anonymous flex-item boxes for bare text in a flex container (`ElementLayoutBox`),
//! - one compact text box per text node (`TextLayoutBox`, carrying no `ComputedStyle`).
//!
//! `LayoutBox` is the 56-byte common header embedded as `base` in both
//! `ElementLayoutBox` and `TextLayoutBox`, with intrusive circular-prev child
//! links (`first_child.?.prev == last_child`) so building the derived tree
//! allocates zero per-box `ArrayList` child buffers. Cold box payloads
//! (`image`, `paint_delta`, `cell_border`, element decoration fragments) live
//! in sparse `BoxTree` maps gated by 1-bit flags in `LayoutBox.bits`.
//!
//! `img` and the built-in `spinner` are replaced elements laid out atomically
//! with their intrinsic cell size. An `img` principal box carries the resolved
//! image; without an image it instead holds one ownerless text box for the
//! element's `alt` attribute, mirroring a browser's alt-text fallback for a
//! broken image. A `spinner` box has no child boxes and paints its current
//! frame glyph.
//! List items carry generated markers outside their inline content. The
//! terminal reserves a shared gutter in the item boxes, so a marker is
//! hit-testable without inserting a text node into the DOM.
//!
//! `display: none` generates nothing; `display: contents` generates no box of
//! its own and its children join the parent's formatting context while still
//! inheriting its computed style and paint declarations.
//!
//! The tree owns layout invalidation. Because boxes copy the resolved style
//! and text data, structural, style and text changes set `needs_rebuild`;
//! `needs_layout` triggers a solve after the rebuild. Per-box `needs_layout`
//! is kept for the future incremental pass.

const std = @import("std");
const dom = @import("../dom/dom.zig");
const list = @import("list.zig");
const image_loader = @import("../image/loader.zig");
const style_mod = @import("../style/style.zig");
const text_engine_mod = @import("../text/engine.zig");

pub const Kind = enum(u3) {
    initial_containing_block,
    element,
    anonymous_inline,
    anonymous_flex_item,
    text,
};

/// One painted line of a text box. `text` points into the layout pass's
/// processed-text arena, which lives until the next solve.
const Unit = style_mod.LayoutUnit;

pub const TextFragment = struct {
    text: []const u8 = "",
    /// Column in the inline run's text, excluding images and box edges.
    /// Soft wraps change x/y without restarting this offset.
    text_column: Unit = Unit.zero,
    x: Unit = Unit.zero,
    y: Unit = Unit.zero,
    width: Unit = Unit.zero,
};

/// One laid-out fragment of a non-atomic inline element. A fragmented inline
/// element can span several lines, so its background and border paint per
/// fragment instead of from one union rect.
pub const InlineFragment = struct {
    x: Unit = Unit.zero,
    y: Unit = Unit.zero,
    w: Unit = Unit.zero,
    h: Unit = Unit.one,
};

/// Display-only truncation of an overflowing inline line. Geometry, text
/// fragments and hit testing keep their untruncated values.
pub const LineEllipsis = struct {
    x: Unit,
    y: Unit,
    height: Unit,
    text_y: Unit,
    /// False when even the first grapheme/atomic item leaves no room for
    /// the ellipsis: CSS clips that first item instead.
    marker: bool,
};

/// Sparse per-tree map of overflow paint records for inline runs that use
/// `text-overflow: ellipsis`. Backed by `BoxTree.scratch` so scenes without
/// ellipsis keep zero per-box overhead and zero map allocations.
pub const LineEllipsisMap = std.AutoHashMapUnmanaged(*const LayoutBox, []LineEllipsis);

pub const ListMarkerMap = std.AutoHashMapUnmanaged(*const LayoutBox, ListMarker);

pub const DecorationFragmentMap = std.AutoHashMapUnmanaged(*const LayoutBox, []TextFragment);
pub const ShapedFragmentMap = std.AutoHashMapUnmanaged(*const LayoutBox, []text_engine_mod.FragmentShape);

pub const BoxImage = struct {
    image: dom.Image,
    entry: ?*image_loader.Entry = null,
    /// Intrinsic size reported by the active `ImageSink` in document layout
    /// units (cells in TUI mode, logical pixels in GUI mode). Null when the
    /// box came from the explicit cell-sized `Node.setImage` API.
    intrinsic: ?image_loader.IntrinsicSize = null,
};

pub const BoxImageMap = std.AutoHashMapUnmanaged(*const LayoutBox, BoxImage);
pub const PaintDeltaMap = std.AutoHashMapUnmanaged(*const LayoutBox, style_mod.PaintStyle);
pub const CellBorderMap = std.AutoHashMapUnmanaged(*const LayoutBox, style_mod.Edges);
pub const OverflowBoundsMap = std.AutoHashMapUnmanaged(*const LayoutBox, style_mod.Rect);

pub const ListMarker = struct {
    text: []const u8,
    width: Unit,
    line_offset: Unit = Unit.zero,
};

pub const BoxBits = packed struct(u32) {
    kind: Kind = .element,
    pointer: style_mod.Pointer = .default,
    needs_layout: bool = true,
    has_text_layout: bool = false,
    has_paint_delta: bool = false,
    has_image: bool = false,
    has_cell_border: bool = false,
    has_decoration_fragments: bool = false,
    white_space: style_mod.WhiteSpace = .normal,
    word_break: style_mod.WordBreak = .normal,
    overflow_wrap: style_mod.OverflowWrap = .normal,
    text_align: style_mod.TextAlign = .left,
    has_paint_order: bool = false,
    has_line_ellipses: bool = false,
    has_list_marker: bool = false,
    has_overflow_bounds: bool = false,
    /// True when at least one strict descendant in this box's subtree is
    /// out-of-flow (`position: absolute` or `.fixed`). Lets `layoutOutOfFlow`
    /// skip static subtrees in O(1).
    has_out_of_flow_descendant: bool = false,
    text_pointer_events: bool = true,
    has_shaped_fragments: bool = false,
    _pad: u2 = 0,
};

/// Common 56-byte header embedded as `base` in `ElementLayoutBox` and `TextLayoutBox`.
pub const LayoutBox = struct {
    parent: ?*LayoutBox = null,
    /// Intrusive next sibling link.
    next: ?*LayoutBox = null,
    /// Intrusive previous sibling link (`first_child.?.prev == last_child`).
    prev: ?*LayoutBox = null,
    /// The DOM element/text node this box was generated from. Null for the
    /// viewport and anonymous boxes.
    owner: ?*dom.Node = null,
    /// Border box.
    rect: style_mod.Rect = .{},
    bits: BoxBits = .{},

    pub inline fn kind(self: *const LayoutBox) Kind {
        return self.bits.kind;
    }

    pub inline fn isText(self: *const LayoutBox) bool {
        return self.bits.kind == .text;
    }

    pub inline fn pointer(self: *const LayoutBox) style_mod.Pointer {
        return self.bits.pointer;
    }

    /// Whether this principal box is replaced content (`img` with an image or
    /// the built-in `<spinner>`). Replaced boxes lay out atomically, size
    /// themselves from intrinsic cells and do not derive normal child boxes.
    pub inline fn isReplaced(self: *const LayoutBox) bool {
        if (self.bits.has_image) return true;
        const owner = self.owner orelse return false;
        return owner.isSpinner();
    }

    pub inline fn setPointer(self: *LayoutBox, p: style_mod.Pointer) void {
        self.bits.pointer = p;
    }

    pub inline fn needsLayout(self: *const LayoutBox) bool {
        return self.bits.needs_layout;
    }

    pub inline fn setNeedsLayout(self: *LayoutBox, value: bool) void {
        self.bits.needs_layout = value;
    }

    pub inline fn asElement(self: *LayoutBox) *ElementLayoutBox {
        std.debug.assert(self.bits.kind != .text);
        return @fieldParentPtr("base", self);
    }

    pub inline fn asElementConst(self: *const LayoutBox) *const ElementLayoutBox {
        std.debug.assert(self.bits.kind != .text);
        return @fieldParentPtr("base", self);
    }

    pub inline fn asText(self: *LayoutBox) *TextLayoutBox {
        std.debug.assert(self.bits.kind == .text);
        return @fieldParentPtr("base", self);
    }

    pub inline fn asTextConst(self: *const LayoutBox) *const TextLayoutBox {
        std.debug.assert(self.bits.kind == .text);
        return @fieldParentPtr("base", self);
    }

    pub inline fn stylePtr(self: *LayoutBox) *style_mod.ComputedStyle {
        return &self.asElement().style;
    }

    pub inline fn styleConst(self: *const LayoutBox) *const style_mod.ComputedStyle {
        return &self.asElementConst().style;
    }

    pub inline fn paddingRect(self: *const LayoutBox) style_mod.Rect {
        if (self.bits.kind == .text) return self.rect;
        return self.asElementConst().padding_rect;
    }

    /// Overflow clips descendants at the padding edge, as in hitTestBoxAt.
    pub fn clippedRect(self: *const LayoutBox) style_mod.Rect {
        var rect = self.rect;
        var ancestor = self.parent;
        while (ancestor) |box| : (ancestor = box.parent) {
            if (box.isText() or box.styleConst().overflow == .visible) continue;
            rect = style_mod.Rect.intersect(rect, box.paddingRect());
            if (rect.isEmpty()) break;
        }
        return rect;
    }

    pub inline fn contentRect(self: *const LayoutBox) style_mod.Rect {
        if (self.bits.kind == .text) return self.rect;
        return self.asElementConst().content_rect;
    }

    pub inline fn firstChild(self: *const LayoutBox) ?*LayoutBox {
        if (self.bits.kind == .text) return null;
        return self.asElementConst().first_child;
    }

    pub inline fn lastChild(self: *const LayoutBox) ?*LayoutBox {
        const first = self.firstChild() orelse return null;
        return first.prev;
    }

    pub inline fn nextSibling(self: *const LayoutBox) ?*LayoutBox {
        return self.next;
    }

    pub inline fn previousSibling(self: *const LayoutBox) ?*LayoutBox {
        const parent = self.parent orelse return null;
        if (parent.firstChild() == self) return null;
        return self.prev;
    }

    pub fn appendChild(self: *LayoutBox, child: *LayoutBox) void {
        const elem = self.asElement();
        child.parent = self;
        child.next = null;
        if (elem.first_child) |first| {
            const last = first.prev.?;
            last.next = child;
            child.prev = last;
            first.prev = child;
        } else {
            elem.first_child = child;
            child.prev = child;
        }
    }

    pub fn unlinkChild(self: *LayoutBox, child: *LayoutBox) void {
        const elem = self.asElement();
        const first = elem.first_child orelse return;
        if (child == first) {
            if (child.next) |next| {
                next.prev = child.prev;
                elem.first_child = next;
            } else {
                elem.first_child = null;
            }
        } else {
            child.prev.?.next = child.next;
            if (child.next) |next| {
                next.prev = child.prev;
            } else {
                first.prev = child.prev;
            }
        }
        child.parent = null;
        child.next = null;
        child.prev = null;
    }

    pub fn clearChildren(self: *LayoutBox) void {
        if (self.bits.kind == .text) return;
        self.asElement().first_child = null;
    }

    pub fn childCount(self: *const LayoutBox) usize {
        var count: usize = 0;
        var child = self.firstChild();
        while (child) |c| : (child = c.next) count += 1;
        return count;
    }

    pub fn childAt(self: *const LayoutBox, index: usize) ?*LayoutBox {
        var i: usize = 0;
        var child = self.firstChild();
        while (child) |c| : (child = c.next) {
            if (i == index) return c;
            i += 1;
        }
        return null;
    }

    /// Keep text flow in the computed style (elements) or packed bits (text).
    /// Anonymous runs take their text defaults from the containing box, even across display: contents.
    pub fn textStyle(self: *const LayoutBox) style_mod.TextStyle {
        if (self.bits.kind == .text) {
            return .{
                .white_space = self.bits.white_space,
                .word_break = self.bits.word_break,
                .overflow_wrap = self.bits.overflow_wrap,
                .text_align = self.bits.text_align,
            };
        }
        var source = self;
        while (source.bits.kind == .anonymous_inline or source.bits.kind == .anonymous_flex_item) {
            source = source.parent orelse break;
        }
        return style_mod.TextStyle.fromComputed(source.asElementConst().style);
    }

    pub fn displayInline(self: *const LayoutBox) bool {
        return switch (self.bits.kind) {
            .element => self.asElementConst().style.display == .inline_,
            .anonymous_inline => true,
            else => false,
        };
    }
};

/// Compact 96-byte leaf box for `.text` nodes (no `ComputedStyle`, no children,
/// no padding/content rects).
pub const TextLayoutBox = struct {
    base: LayoutBox,
    /// Text content for a `.text` box.
    text: []const u8 = "",
    /// Painted line fragments for a `.text` box. Populated by the layout pass
    /// that places the box; empty means "paint the whole text at `rect`".
    text_fragments: []TextFragment = &.{},
    /// Shared paint style from the editor's class cache or `Document.internPaint`.
    paint_ref: ?*const style_mod.PaintStyle = null,
};

/// Container/element box for viewport root, principal element, anonymous inline,
/// and anonymous flex-item boxes.
pub const ElementLayoutBox = struct {
    base: LayoutBox,
    /// First child in intrusive circular-prev child list (`first_child.?.prev == last_child`).
    first_child: ?*LayoutBox = null,
    /// Border box inset by the border widths.
    padding_rect: style_mod.Rect = .{},
    /// Padding box inset by the padding: the content box.
    content_rect: style_mod.Rect = .{},
    /// Per-line border boxes for a fragmented non-atomic inline element.
    inline_fragments: []InlineFragment = &.{},
    /// Cached max-content width of the box's flow content.
    max_content_width: Unit = Unit.zero,
    max_content_epoch: u32 = 0,
    style: style_mod.ComputedStyle = .{},
};

/// Zero-allocation intrusive accumulator for a contiguous inline/text run during box derivation.
const BoxRun = struct {
    first: ?*LayoutBox = null,

    fn isEmpty(self: BoxRun) bool {
        return self.first == null;
    }

    fn append(self: *BoxRun, item: *LayoutBox) void {
        item.next = null;
        if (self.first) |first| {
            const last = first.prev.?;
            last.next = item;
            item.prev = last;
            first.prev = item;
        } else {
            self.first = item;
            item.prev = item;
        }
    }

    fn takeInto(self: *BoxRun, target: *LayoutBox) void {
        const first = self.first orelse return;
        self.first = null;
        const elem = target.asElement();
        var child: ?*LayoutBox = first;
        while (child) |c| : (child = c.next) c.parent = target;
        if (elem.first_child) |existing| {
            const existing_last = existing.prev.?;
            const run_last = first.prev.?;
            existing_last.next = first;
            first.prev = existing_last;
            existing.prev = run_last;
        } else {
            elem.first_child = first;
        }
    }
};

pub const default_layout_scratch_limit: usize = 32 * 1024 * 1024;

pub const BoxTree = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// Per-solve scratch: processed text, break lists, line boxes and text
    /// fragments. It is reset at the start of every layout pass and stays alive
    /// through paint and hit testing.
    scratch: std.heap.ArenaAllocator,
    root: *LayoutBox,
    node_generation: dom.Document.Generation = .{},
    node_boxes: std.AutoHashMapUnmanaged(*dom.Node, *LayoutBox) = .empty,
    /// Sparse overflow ellipsis records for inline runs, backed by `scratch`.
    line_ellipses: LineEllipsisMap = .empty,
    /// Rare generated content, owned by the derived tree's arena.
    list_markers: ListMarkerMap = .empty,
    /// Rare z-index reordered child slices, owned by `arena`.
    paint_children: std.AutoHashMapUnmanaged(*const LayoutBox, []*LayoutBox) = .empty,
    /// Sparse replaced `img` payloads, backed by `arena` (gated by `bits.has_image`).
    images: BoxImageMap = .empty,
    /// Sparse `display: contents` inherited paint deltas, backed by `arena` (gated by `bits.has_paint_delta`).
    paint_deltas: PaintDeltaMap = .empty,
    /// Sparse cell-border protocol edges, backed by `arena` (gated by `bits.has_cell_border`).
    cell_border_edges: CellBorderMap = .empty,
    /// Sparse decoration fragments for `<table>`, `<hr>`, `<summary>` boxes, backed by `scratch`
    /// (gated by `bits.has_decoration_fragments`).
    decoration_fragments: DecorationFragmentMap = .empty,
    /// Sparse per-fragment vertical metrics and shaped-run indices for GUI text
    /// engines, backed by `scratch` (gated by `bits.has_shaped_fragments`).
    shaped_fragments: ShapedFragmentMap = .empty,
    /// Arena-backed list of shaped runs produced during the last layout pass.
    shaped_runs: std.ArrayListUnmanaged(text_engine_mod.ShapedRun) = .empty,
    /// Sparse visual overflow bounds for boxes whose descendants extend beyond `rect`,
    /// backed by `scratch` (gated by `bits.has_overflow_bounds`). Populated lazily only
    /// when uncached hit testing needs `overflow: visible` pruning.
    overflow_bounds: OverflowBoundsMap = .empty,
    overflow_bounds_valid: bool = false,
    /// Lazy hit-test cache: 1-entry `last_hit` (0 heap bytes) plus a reusable viewport
    /// cell grid built only after repeated distinct misses on an unchanged layout.
    hit_cache: HitCache = .{},
    /// Intrusive freelists of dropped `ElementLayoutBox` / `TextLayoutBox`
    /// headers (linked via `LayoutBox.next`) recycled across `rebuildSubtree`
    /// and `removeSubtree` without growing `arena`. Cleared when `arena` resets.
    free_elements: ?*LayoutBox = null,
    free_texts: ?*LayoutBox = null,

    /// A structure, style or text change needs the boxes rebuilt from the DOM.
    needs_rebuild: bool = true,
    /// The rebuilt boxes need the layout solved. Per-box `needs_layout` records
    /// which subtrees are dirty; the current pass still solves all.
    needs_layout: bool = true,
    /// Epoch for cached max-content widths. It only changes when the
    /// document's measurement callback or tab size changes, so ordinary solves
    /// and retained subtree solves reuse previous measurements.
    intrinsic_epoch: u32 = 1,
    intrinsic_measure_width: ?*const fn (u21) u2 = null,
    intrinsic_tab_size: ?usize = null,
    /// Budget for the per-solve scratch arena on the incremental
    /// `layoutSubtree` path. Crossing it marks the tree for a full rebuild,
    /// which resets scratch; `layoutTree` never marks itself, so a legitimate
    /// one-shot solve of a huge scene cannot loop.
    layout_scratch_limit: usize = default_layout_scratch_limit,
    /// The terminal implements the cell-border protocol. Borders paint as cell
    /// attributes on the box edge and do not reserve cells, so `width`,
    /// `height`, padding and content geometry ignore the border widths.
    cell_borders: bool = false,
    /// When false, DOM mutations do not invalidate the tree. The retained
    /// editor view owns a stable document and explicitly marks the line/row
    /// subtrees it changed, like WebKit's layout invalidation on a dirty
    /// subtree. Generic surfaces keep the automatic path.
    auto_invalidate: bool = true,

    fn allocElementBox(self: *BoxTree) !*ElementLayoutBox {
        if (self.free_elements) |head| {
            self.free_elements = head.next;
            return @fieldParentPtr("base", head);
        }
        return self.arena.allocator().create(ElementLayoutBox);
    }

    fn allocTextBox(self: *BoxTree) !*TextLayoutBox {
        if (self.free_texts) |head| {
            self.free_texts = head.next;
            return @fieldParentPtr("base", head);
        }
        return self.arena.allocator().create(TextLayoutBox);
    }

    pub inline fn imageFor(self: *const BoxTree, current: *const LayoutBox) ?BoxImage {
        if (!current.bits.has_image) return null;
        return self.images.get(current);
    }

    pub fn setImageFor(self: *BoxTree, current: *LayoutBox, value: ?BoxImage) !void {
        if (value) |img| {
            try self.images.put(self.arena.allocator(), current, img);
            current.bits.has_image = true;
        } else if (current.bits.has_image) {
            _ = self.images.remove(current);
            current.bits.has_image = false;
        }
    }

    pub inline fn paintDeltaFor(self: *const BoxTree, current: *const LayoutBox) style_mod.PaintStyle {
        if (!current.bits.has_paint_delta) return .{};
        return self.paint_deltas.get(current) orelse .{};
    }

    pub fn setPaintDeltaFor(self: *BoxTree, current: *LayoutBox, delta: style_mod.PaintStyle) !void {
        if (!std.meta.eql(delta, style_mod.PaintStyle{})) {
            try self.paint_deltas.put(self.arena.allocator(), current, delta);
            current.bits.has_paint_delta = true;
        } else if (current.bits.has_paint_delta) {
            _ = self.paint_deltas.remove(current);
            current.bits.has_paint_delta = false;
        }
    }

    pub inline fn cellBorderFor(self: *const BoxTree, current: *const LayoutBox) style_mod.Edges {
        if (!current.bits.has_cell_border) return .{};
        return self.cell_border_edges.get(current) orelse .{};
    }

    pub fn setCellBorderFor(self: *BoxTree, current: *LayoutBox, edges: style_mod.Edges) !void {
        if (edges.top.raw > 0 or edges.right.raw > 0 or edges.bottom.raw > 0 or edges.left.raw > 0) {
            try self.cell_border_edges.put(self.arena.allocator(), current, edges);
            current.bits.has_cell_border = true;
        } else if (current.bits.has_cell_border) {
            _ = self.cell_border_edges.remove(current);
            current.bits.has_cell_border = false;
        }
    }

    pub inline fn decorationFragmentsFor(self: *const BoxTree, current: *const LayoutBox) []TextFragment {
        if (!current.bits.has_decoration_fragments) return &.{};
        return self.decoration_fragments.get(current) orelse &.{};
    }

    pub inline fn fragmentShapesFor(self: *const BoxTree, current: *const LayoutBox) []const text_engine_mod.FragmentShape {
        if (!current.bits.has_shaped_fragments) return &.{};
        return self.shaped_fragments.get(current) orelse &.{};
    }

    pub inline fn shapedRun(self: *const BoxTree, index: u32) ?text_engine_mod.ShapedRun {
        if (index == text_engine_mod.no_shaped_run or index >= self.shaped_runs.items.len) return null;
        return self.shaped_runs.items[index];
    }

    /// Visual/hit-test bounding rect covering `current` and all clipped descendants.
    /// Returns `current.rect` in O(1) when descendants stay inside the border box.
    pub inline fn subtreeRect(self: *const BoxTree, current: *const LayoutBox) style_mod.Rect {
        if (!current.bits.has_overflow_bounds) return current.rect;
        return self.overflow_bounds.get(current) orelse current.rect;
    }

    pub fn setOverflowBounds(self: *BoxTree, current: *LayoutBox, bounds: style_mod.Rect) !void {
        if (rectContainsRect(current.rect, bounds)) {
            if (current.bits.has_overflow_bounds) {
                _ = self.overflow_bounds.remove(current);
                current.bits.has_overflow_bounds = false;
            }
            return;
        }
        try self.overflow_bounds.put(self.scratch.allocator(), current, bounds);
        current.bits.has_overflow_bounds = true;
    }

    /// Expands ancestor `overflow_bounds` conservatively after an incremental
    /// subtree solve or translation so pruning never drops a moved/grown child.
    pub fn propagateSubtreeRectUp(self: *BoxTree, child: *const LayoutBox) void {
        var child_bounds = self.subtreeRect(child);
        var ancestor = child.parent;
        while (ancestor) |parent| : (ancestor = parent.parent) {
            if (parent.isText()) continue;
            const elem = parent.asElementConst();
            const contributed = if (elem.style.overflow != .visible)
                style_mod.Rect.intersect(child_bounds, elem.padding_rect)
            else
                child_bounds;
            const current_bounds = self.subtreeRect(parent);
            if (rectContainsRect(current_bounds, contributed)) break;
            const expanded = style_mod.Rect.unite(current_bounds, contributed);
            self.setOverflowBounds(parent, expanded) catch {
                // On OOM fall back to marking full rebuild on next ensureLayout.
                self.markFullRebuild();
                return;
            };
            child_bounds = expanded;
        }
    }

    pub inline fn invalidateHitCache(self: *BoxTree) void {
        self.hit_cache.invalidate();
    }

    pub inline fn invalidateOverflowBounds(self: *BoxTree) void {
        self.overflow_bounds_valid = false;
    }

    /// Computes sparse `overflow_bounds` lazily when uncached hit testing runs
    /// on a viewport too large for `HitGrid`.
    pub fn ensureOverflowBounds(self: *BoxTree) void {
        if (self.overflow_bounds_valid) return;
        self.overflow_bounds = .empty;
        _ = self.computeOverflowBoundsSubtree(self.root) catch {
            self.overflow_bounds_valid = false;
            return;
        };
        self.overflow_bounds_valid = true;
    }

    fn computeOverflowBoundsSubtree(self: *BoxTree, current: *LayoutBox) std.mem.Allocator.Error!style_mod.Rect {
        if (current.isText()) return current.rect;
        const elem = current.asElement();
        if (current.kind() == .element and elem.style.display == .none) {
            current.bits.has_overflow_bounds = false;
            return .{};
        }
        var own = current.rect;
        if (current.bits.has_decoration_fragments) {
            for (self.decorationFragmentsFor(current)) |frag| {
                own = style_mod.Rect.unite(own, .{ .x = frag.x, .y = frag.y, .w = frag.width, .h = Unit.one });
            }
        }
        var children_bounds = style_mod.Rect{};
        var cursor = elem.first_child;
        while (cursor) |child| : (cursor = child.next) {
            const child_bounds = try self.computeOverflowBoundsSubtree(child);
            children_bounds = style_mod.Rect.unite(children_bounds, child_bounds);
        }
        const clipped_children = if (elem.style.overflow != .visible)
            style_mod.Rect.intersect(children_bounds, elem.padding_rect)
        else
            children_bounds;
        const total = style_mod.Rect.unite(own, clipped_children);
        if (rectContainsRect(current.rect, total)) {
            current.bits.has_overflow_bounds = false;
        } else {
            try self.overflow_bounds.put(self.scratch.allocator(), current, total);
            current.bits.has_overflow_bounds = true;
        }
        return total;
    }

    /// Returns a z-index sorted override slice when children are not painted in
    /// tree order, or null when callers should iterate intrusive children directly.
    pub inline fn paintOrderOverride(self: *const BoxTree, parent: *const LayoutBox) ?[]const *LayoutBox {
        if (parent.bits.has_paint_order) {
            return self.paint_children.get(parent);
        }
        return null;
    }

    fn stackLevel(child: *const LayoutBox) i32 {
        if (child.isText()) return 0;
        const style = child.styleConst();
        if (style.position == .static and (child.parent == null or child.parent.?.styleConst().display != .flex)) return 0;
        return style.z_index;
    }

    fn paintsBefore(_: void, first: *LayoutBox, second: *LayoutBox) bool {
        return stackLevel(first) < stackLevel(second);
    }

    fn updatePaintOrder(self: *BoxTree, parent: *LayoutBox) !void {
        const first = parent.firstChild() orelse {
            if (parent.bits.has_paint_order) {
                _ = self.paint_children.remove(parent);
                parent.bits.has_paint_order = false;
            }
            return;
        };
        var sorted = true;
        var count: usize = 1;
        var prev_level = stackLevel(first);
        var cur = first.next;
        while (cur) |child| : (cur = child.next) {
            const level = stackLevel(child);
            if (level < prev_level) sorted = false;
            prev_level = level;
            count += 1;
        }
        if (sorted) {
            if (parent.bits.has_paint_order) {
                _ = self.paint_children.remove(parent);
                parent.bits.has_paint_order = false;
            }
            return;
        }
        const allocator = self.arena.allocator();
        const order = if (parent.bits.has_paint_order) blk: {
            const prior = self.paint_children.get(parent).?;
            break :blk if (prior.len == count) prior else try allocator.alloc(*LayoutBox, count);
        } else try allocator.alloc(*LayoutBox, count);
        var i: usize = 0;
        var c: ?*LayoutBox = first;
        while (c) |child| : (c = child.next) {
            order[i] = child;
            i += 1;
        }
        std.mem.sort(*LayoutBox, order, {}, paintsBefore);
        try self.paint_children.put(allocator, parent, order);
        parent.bits.has_paint_order = true;
    }

    pub fn init(allocator: std.mem.Allocator) !BoxTree {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const root = try arena.allocator().create(ElementLayoutBox);
        root.* = .{
            .base = .{ .bits = .{ .kind = .initial_containing_block } },
            .style = rootStyle(),
        };
        return .{
            .allocator = allocator,
            .arena = arena,
            .scratch = std.heap.ArenaAllocator.init(allocator),
            .root = &root.base,
        };
    }

    pub fn create(allocator: std.mem.Allocator) !*BoxTree {
        const self = try allocator.create(BoxTree);
        errdefer allocator.destroy(self);
        self.* = try init(allocator);
        return self;
    }

    pub fn deinit(self: *BoxTree) void {
        self.hit_cache.deinit(self.allocator);
        self.releaseNodeMappings();
        self.node_boxes.deinit(self.allocator);
        self.scratch.deinit();
        self.arena.deinit();
    }

    fn releaseNodeMappings(self: *BoxTree) void {
        if (self.node_generation.isCurrent()) {
            var owners = self.node_boxes.keyIterator();
            while (owners.next()) |owner| owner.*.release();
        }
        self.node_boxes.clearRetainingCapacity();
    }

    fn mapBox(self: *BoxTree, node: *dom.Node, box: *LayoutBox) !void {
        const entry = try self.node_boxes.getOrPut(self.allocator, node);
        if (!entry.found_existing) _ = node.retain();
        entry.value_ptr.* = box;
    }

    pub fn destroy(self: *BoxTree) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    pub fn observer(self: *BoxTree) dom.MutationObserver {
        return .{
            .context = self,
            .on_mutation = onMutation,
            .on_reset = onReset,
            .on_hit_test_invalidated = onHitTestInvalidated,
        };
    }

    /// Returns a geometry provider backed by this tree's mapped boxes. Callers
    /// that install it on a `Document` must clear it (`doc.setGeometryProvider(null)`)
    /// before destroying this tree, as `Surface.deinit` does.
    pub fn geometryProvider(self: *BoxTree) dom.GeometryProvider {
        return .{
            .context = self,
            .bounding_rect = boundingRect,
            .clipped_bounding_rect = clippedBoundingRect,
            .element_from_point = hitCell,
            .text_column_at = textColumnAt,
            .text_column_at_logical = textColumnAtLogical,
            .list_marker = listMarker,
        };
    }

    fn listMarker(context: *anyopaque, node: *const dom.Node) []const u8 {
        const self: *const BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return "";
        const current = self.node_boxes.get(@constCast(node)) orelse return "";
        return if (self.list_markers.get(current)) |marker| marker.text else "";
    }

    // Like WebKit's RenderText::positionForPoint, pick the nearest line
    // first, then clamp the pointer to the text fragment on that line.
    const TextHit = struct {
        column: ?usize = null,
        dy: u32 = std.math.maxInt(u32),
        dx: u32 = std.math.maxInt(u32),

        fn visit(self: *TextHit, current: *const LayoutBox, x: Unit, y: Unit) void {
            if (current.isText()) {
                for (current.asTextConst().text_fragments) |fragment| {
                    const dy = @abs(y.sub(fragment.y).raw);
                    const local = x.sub(fragment.x);
                    const offset = local.clamp(Unit.zero, fragment.width);
                    const dx = @abs(local.sub(offset).raw);
                    if (dy > self.dy or (dy == self.dy and dx >= self.dx)) continue;
                    self.* = .{ .column = fragment.text_column.add(offset).snap(), .dy = dy, .dx = dx };
                }
                return;
            }
            var child = current.firstChild();
            while (child) |c| : (child = c.next) {
                if (c.isText() or c.displayInline()) self.visit(c, x, y);
            }
        }
    };

    fn textColumnAt(context: *anyopaque, row: *const dom.Node, col: usize, line: usize) ?usize {
        const self: *const BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return null;
        const current = self.node_boxes.get(@constCast(row)) orelse return null;
        if (self.list_markers.get(current)) |marker| {
            const content_rect = current.contentRect();
            const local = Unit.fromUsize(col).sub(content_rect.x);
            if (local.raw < 0 and line == content_rect.y.add(marker.line_offset).snap())
                return local.add(marker.width).snap();
        }
        var hit = TextHit{};
        hit.visit(current, Unit.fromUsize(col), Unit.fromUsize(line));
        return hit.column;
    }

    const LogicalTextHit = struct {
        tree: *const BoxTree,
        doc: *dom.Document,
        column: ?usize = null,
        dy: u64 = std.math.maxInt(u64),
        dx: u64 = std.math.maxInt(u64),

        fn visit(self: *LogicalTextHit, current: *const LayoutBox, x: Unit, y: Unit) void {
            if (current.isText()) {
                const font = if (current.parent) |p|
                    text_engine_mod.FontDesc.fromComputed(p.styleConst())
                else
                    text_engine_mod.FontDesc{};
                const engine = self.doc.textEngine();
                const shapes = self.tree.fragmentShapesFor(current);
                for (current.asTextConst().text_fragments, 0..) |fragment, idx| {
                    const shape = if (idx < shapes.len) shapes[idx] else text_engine_mod.FragmentShape{
                        .height = self.doc.viewport.cell_height,
                        .baseline = self.doc.viewport.cell_height,
                    };
                    const frag_bottom = fragment.y.add(shape.height);
                    const dy: u64 = if (y.raw < fragment.y.raw)
                        @intCast(@as(i64, fragment.y.raw) - @as(i64, y.raw))
                    else if (y.raw >= frag_bottom.raw)
                        @intCast(@as(i64, y.raw) - @as(i64, frag_bottom.raw) + 1)
                    else
                        0;
                    const local = x.sub(fragment.x);
                    const clamped = local.clamp(Unit.zero, fragment.width);
                    const dx: u64 = @abs(@as(i64, local.raw) - @as(i64, clamped.raw));
                    if (dy > self.dy or (dy == self.dy and dx >= self.dx)) continue;
                    const byte_idx = engine.byteIndexForX(font, fragment.text, clamped);
                    const col_in_frag = self.doc.measureText(fragment.text[0..@min(byte_idx, fragment.text.len)]);
                    self.column = fragment.text_column.snap() + col_in_frag;
                    self.dy = dy;
                    self.dx = dx;
                }
                return;
            }
            var child = current.firstChild();
            while (child) |c| : (child = c.next) {
                if (c.isText() or c.displayInline()) self.visit(c, x, y);
            }
        }
    };

    fn textColumnAtLogical(context: *anyopaque, row: *const dom.Node, x: Unit, y: Unit) ?usize {
        const self: *const BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return null;
        const current = self.node_boxes.get(@constCast(row)) orelse return null;
        const doc = row.ownerDocument();
        if (self.list_markers.get(current)) |marker| {
            const content_rect = current.contentRect();
            const marker_top = content_rect.y.add(marker.line_offset);
            const marker_bottom = marker_top.add(doc.viewport.cell_height);
            if (x.raw < content_rect.x.raw and y.raw >= marker_top.raw and y.raw < marker_bottom.raw) {
                const font = text_engine_mod.FontDesc.fromComputed(current.styleConst());
                const local = x.sub(content_rect.x.sub(marker.width)).clamp(Unit.zero, marker.width);
                const byte_idx = doc.textEngine().byteIndexForX(font, marker.text, local);
                return doc.measureText(marker.text[0..@min(byte_idx, marker.text.len)]);
            }
        }
        var hit = LogicalTextHit{ .tree = self, .doc = doc };
        hit.visit(current, x, y);
        return hit.column;
    }

    fn hitCell(context: *anyopaque, col: usize, row: usize) ?*dom.Node {
        const self: *BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return null;
        return self.elementFromPointCached(style_mod.LayoutUnit.fromUsize(col).add(style_mod.LayoutUnit.half), style_mod.LayoutUnit.fromUsize(row).add(style_mod.LayoutUnit.half));
    }

    fn boundingRect(context: *anyopaque, node: *const dom.Node) style_mod.Rect {
        const self: *const BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return .{};
        const layout_box = self.node_boxes.get(@constCast(node)) orelse return .{};
        return layout_box.rect;
    }

    fn clippedBoundingRect(context: *anyopaque, node: *const dom.Node) style_mod.Rect {
        const self: *const BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return .{};
        const layout_box = self.node_boxes.get(@constCast(node)) orelse return .{};
        return layout_box.clippedRect();
    }

    pub fn find(self: *const BoxTree, node: *dom.Node) ?*LayoutBox {
        return self.node_boxes.get(node);
    }

    /// The element under a viewport point (terminal cells), or null when no box
    /// contains it. The tree is walked in reverse paint order, so a later
    /// sibling wins, and clipping follows `overflow` as the painter does. A hit
    /// on a text box retargets to its parent element, like `elementFromPoint`.
    ///
    /// The tree must have been laid out; `Window.elementFromPoint` does that
    /// before calling here.
    pub fn elementFromPoint(self: *const BoxTree, x: Unit, y: Unit) ?*dom.Node {
        const hit = self.hitBoxReadOnly(x, y) orelse return null;
        return elementForNode(hit.owner.?);
    }

    /// Cached variant used by mutable owners (`Window`, `GeometryProvider`).
    /// Reuses `last_hit` for repeated queries at the same cell and lazily builds
    /// a viewport `HitGrid` after repeated distinct misses on a static layout.
    pub fn elementFromPointCached(self: *BoxTree, x: Unit, y: Unit) ?*dom.Node {
        const hit = self.hitBoxCached(x, y) orelse return null;
        return elementForNode(hit.owner.?);
    }

    /// The computed mouse pointer shape under a viewport point, or null when no
    /// box contains it. Hit testing follows paint order and clipping exactly
    /// like `elementFromPoint`; text hits read the text box's inherited shape.
    ///
    /// The tree must have been laid out; `Window.pointerAt` does that before
    /// calling here.
    pub fn pointerAt(self: *const BoxTree, x: Unit, y: Unit) ?style_mod.Pointer {
        const hit = self.hitBoxReadOnly(x, y) orelse return null;
        return hit.pointer();
    }

    pub fn pointerAtCached(self: *BoxTree, x: Unit, y: Unit) ?style_mod.Pointer {
        const hit = self.hitBoxCached(x, y) orelse return null;
        return hit.pointer();
    }

    fn hitBoxReadOnly(self: *const BoxTree, x: Unit, y: Unit) ?*const LayoutBox {
        const cell_x = x.floor();
        const cell_y = y.floor();
        if (self.hit_cache.lookup(cell_x, cell_y)) |cached| return cached;
        const root_clip = CellClip.fromRect(self.root.rect);
        if (!root_clip.contains(cell_x, cell_y)) return null;
        return hitTestBoxAt(self, self.root, cell_x, cell_y, root_clip);
    }

    fn hitBoxCached(self: *BoxTree, x: Unit, y: Unit) ?*const LayoutBox {
        const cell_x = x.floor();
        const cell_y = y.floor();
        if (self.hit_cache.lookup(cell_x, cell_y)) |cached| return cached;

        const root_clip = CellClip.fromRect(self.root.rect);
        if (!root_clip.contains(cell_x, cell_y)) return null;

        if (self.hit_cache.misses_since_invalidate >= HitCache.grid_build_threshold) {
            if (root_clip.left == 0 and root_clip.top == 0 and root_clip.right > 0 and root_clip.bottom > 0) {
                const cols: usize = @intCast(root_clip.right);
                const rows: usize = @intCast(root_clip.bottom);
                if (self.hit_cache.buildGrid(self, cols, rows, root_clip)) {
                    return self.hit_cache.grid[@as(usize, @intCast(cell_y)) * cols + @as(usize, @intCast(cell_x))];
                }
            }
            // Fallback for oversized viewports that skip HitGrid: build lazy
            // overflow bounds so repeated uncached hit tests prune overflow:visible.
            self.ensureOverflowBounds();
        }

        const hit = hitTestBoxAt(self, self.root, cell_x, cell_y, root_clip);
        self.hit_cache.recordLast(cell_x, cell_y, hit);
        return hit;
    }

    /// Capacity of the per-solve scratch arena. Retained hosts use this to
    /// bound incremental text-fragment growth, which cannot be reclaimed by
    /// `layoutSubtree` because clean boxes still point into the arena.
    pub fn layoutScratchBytes(self: *const BoxTree) usize {
        return self.scratch.queryCapacity();
    }

    /// Sets the per-solve scratch budget used by `layoutSubtree`. Tests use a
    /// tiny value to exercise the fallback without allocating 32 MB.
    pub fn setLayoutScratchLimit(self: *BoxTree, bytes: usize) void {
        self.layout_scratch_limit = @max(bytes, 1);
    }

    /// Called after an incremental subtree solve. If scratch has grown past the
    /// budget, mark the tree for a full rebuild; the next `ensureLayout` uses
    /// `rebuild` + `layoutTree`, which replaces and resets scratch. This keeps
    /// the memory bound in the UI library and out of retained-view hosts.
    pub fn checkLayoutScratchBudget(self: *BoxTree) void {
        if (self.scratch.queryCapacity() <= self.layout_scratch_limit) return;
        self.needs_rebuild = true;
        self.needs_layout = true;
    }

    pub fn clearNeedsLayout(self: *BoxTree) void {
        // Per-box bits are cleared by the layout pass's `clearNeedsLayoutSubtree` walk. The
        // tree flag is the only one observed by `Surface.ensureLayout`.
        self.needs_layout = false;
    }

    /// Refreshes the measurement-settings epoch when the document's width
    /// callback or tab size changes. A change only bumps the epoch; boxes keep
    /// their stale values until the next ask and then recompute.
    pub fn syncIntrinsicSettings(self: *BoxTree, doc: *const dom.Document) void {
        if (self.intrinsic_measure_width == doc.measure_width and
            self.intrinsic_tab_size == doc.tab_size)
        {
            return;
        }
        self.intrinsic_measure_width = doc.measure_width;
        self.intrinsic_tab_size = doc.tab_size;
        self.intrinsic_epoch +%= 1;
        if (self.intrinsic_epoch == 0) self.intrinsic_epoch = 1;
    }

    fn invalidateIntrinsicAncestors(start: ?*LayoutBox) void {
        var current = start;
        while (current) |box| : (current = box.parent) {
            if (!box.isText()) box.asElement().max_content_epoch = 0;
        }
    }

    /// Switches automatic mutation invalidation. The retained editor view
    /// turns it off after the initial full build and drives the tree through
    /// the explicit subtree calls below.
    pub fn setAutoInvalidate(self: *BoxTree, enabled: bool) void {
        self.auto_invalidate = enabled;
    }

    pub fn markFullRebuild(self: *BoxTree) void {
        self.needs_rebuild = true;
        self.needs_layout = true;
    }

    /// Creates boxes for a newly attached DOM node and appends them under its
    /// parent's box. Returns the new box, or null when the node has no parent
    /// box yet (the caller then falls back to a full rebuild).
    pub fn addSubtree(self: *BoxTree, node: *dom.Node) !?*LayoutBox {
        const parent_node = node.parent orelse return null;
        const parent_box = self.node_boxes.get(parent_node) orelse return null;
        const inherited = parent_box.styleConst();
        const parent_delta = self.paintDeltaFor(parent_box);
        const box = switch (node.kind()) {
            .text => try createTextBox(self, parent_box, node, node.asText(), inherited, parent_delta),
            .element => blk: {
                const element = node.asElement();
                const computed = elementStyle(inherited, node, element);
                switch (computed.display) {
                    .none => return null,
                    .contents => return null,
                    else => {},
                }
                const created = try createElementBox(self, parent_box, node, element, &computed, parent_delta);
                try populateBox(self, created, node, element, &computed, parent_delta);
                break :blk created;
            },
        };
        parent_box.appendChild(box);
        if (!box.isText() and box.styleConst().display == .list_item) self.markFullRebuild();
        try self.updatePaintOrder(parent_box);
        if (box.kind() == .element) {
            box.setNeedsLayout(true);
        } else {
            parent_box.setNeedsLayout(true);
        }
        invalidateIntrinsicAncestors(parent_box);
        self.invalidateOverflowBounds();
        self.invalidateHitCache();
        return box;
    }

    /// Drops the box subtree for a detached DOM node. Absolute siblings are
    /// unaffected, so this does not need a layout pass.
    pub fn removeSubtree(self: *BoxTree, node: *dom.Node) void {
        const box = self.node_boxes.get(node) orelse return;
        if (!box.isText() and box.styleConst().display == .list_item) self.markFullRebuild();
        if (box.parent) |parent| {
            parent.unlinkChild(box);
            if (parent.bits.has_paint_order) if (self.paint_children.getPtr(parent)) |stored| {
                const order = stored.*;
                for (order, 0..) |child, index| {
                    if (child != box) continue;
                    @memmove(order[index .. order.len - 1], order[index + 1 ..]);
                    stored.* = order[0 .. order.len - 1];
                    break;
                }
            };
            invalidateIntrinsicAncestors(parent);
        }
        removeBoxMappings(self, box);
        self.invalidateOverflowBounds();
        self.invalidateHitCache();
    }

    /// Rebuilds the box children of `node` from the DOM and marks the box for
    /// a targeted layout. Used for a line whose text runs changed and for the
    /// gutter/scrollbar/status parts that update their own subtree.
    pub fn rebuildSubtree(self: *BoxTree, node: *dom.Node) !?*LayoutBox {
        const box = self.node_boxes.get(node) orelse return self.addSubtree(node);
        var old_child = box.firstChild();
        while (old_child) |child| {
            const next = child.next;
            removeBoxMappings(self, child);
            old_child = next;
        }
        box.clearChildren();
        if (box.bits.has_paint_order) {
            _ = self.paint_children.remove(box);
            box.bits.has_paint_order = false;
        }
        if (node.kind() == .element) {
            const elem_box = box.asElement();
            box.bits.has_out_of_flow_descendant = false;
            const default_inherited = style_mod.ComputedStyle{};
            const inherited = if (box.parent) |parent| parent.styleConst() else &default_inherited;
            const computed = elementStyle(inherited, node, node.asElement());
            if (elem_box.style.display == .list_item or computed.display == .list_item) self.markFullRebuild();
            if (computed.pointer != box.pointer()) resolvePointers(box, computed.pointer);
            elem_box.style = computed;
            if (computed.position == .absolute or computed.position == .fixed) {
                markOutOfFlowUp(box.parent);
            }
            box.setPointer(computed.pointer);
            try self.setImageFor(box, elementImage(node, node.asElement()));
            if (self.cell_borders) {
                try self.setCellBorderFor(box, style_mod.borderWidthsPtr(&computed));
                elem_box.style.border = .{};
            } else if (box.bits.has_cell_border) {
                try self.setCellBorderFor(box, .{});
            }
            const paint_delta = self.paintDeltaFor(box);
            try populateBox(self, box, node, node.asElement(), &computed, paint_delta);
            if (box.parent) |parent| try self.updatePaintOrder(parent);
            elem_box.max_content_epoch = 0;
        }
        invalidateIntrinsicAncestors(box.parent);
        box.setNeedsLayout(true);
        self.invalidateOverflowBounds();
        self.invalidateHitCache();
        return box;
    }

    /// Shifts an existing box subtree by a cell delta without re-running text
    /// layout. Used when a retained line only moves to another row.
    pub fn translateSubtree(self: *BoxTree, node: *dom.Node, dx: Unit, dy: Unit) bool {
        const box = self.node_boxes.get(node) orelse return false;
        if (node.kind() == .element) {
            const elem_box = box.asElement();
            const default_inherited = style_mod.ComputedStyle{};
            const inherited = if (box.parent) |parent| parent.styleConst() else &default_inherited;
            const computed = elementStyle(inherited, node, node.asElement());
            var effective = computed;
            if (self.cell_borders) effective.border = .{};
            if (!std.meta.eql(effective, elem_box.style)) {
                // The cached intrinsic size runs through the changed style and
                // this subtree's inherited text properties.
                elem_box.style = effective;
                if (effective.position == .absolute or effective.position == .fixed) {
                    markOutOfFlowUp(box.parent);
                }
                if (self.cell_borders) {
                    self.setCellBorderFor(box, style_mod.borderWidthsPtr(&computed)) catch {};
                }
                invalidateIntrinsicSubtree(box);
                invalidateIntrinsicAncestors(box.parent);
            }
            if (computed.pointer != box.pointer()) resolvePointers(box, computed.pointer);
        }
        if (dx.raw == 0 and dy.raw == 0) return true;
        if (self.overflow_bounds_valid) {
            shiftBoxWithOverflow(box, &self.line_ellipses, &self.decoration_fragments, &self.overflow_bounds, dx, dy);
            self.propagateSubtreeRectUp(box);
        } else {
            shiftBox(box, &self.line_ellipses, &self.decoration_fragments, dx, dy);
        }
        self.invalidateHitCache();
        return true;
    }

    /// Discards the derived tree and rebuilds it from the current DOM,
    /// retaining arena, scratch, and `node_boxes` capacity across rebuilds
    /// (up to a bounded limit so transient spikes release memory) to avoid
    /// steady-state OS mmap/munmap churn and hash-map regrowth.
    pub fn rebuild(self: *BoxTree, doc: *dom.Document) !void {
        const arena_retain_limit: usize = 4 * 1024 * 1024;
        self.needs_rebuild = true;
        self.needs_layout = true;
        self.releaseNodeMappings();
        self.node_generation = doc.currentGeneration();
        self.line_ellipses = .empty;
        self.list_markers = .empty;
        self.paint_children = .empty;
        self.images = .empty;
        self.paint_deltas = .empty;
        self.cell_border_edges = .empty;
        self.decoration_fragments = .empty;
        self.shaped_fragments = .empty;
        self.shaped_runs = .empty;
        self.overflow_bounds = .empty;
        self.overflow_bounds_valid = false;
        self.invalidateHitCache();
        self.free_elements = null;
        self.free_texts = null;
        _ = self.arena.reset(if (self.arena.queryCapacity() > arena_retain_limit) .free_all else .retain_capacity);

        // Pre-size `node_boxes` once from live DOM node count to avoid repeated
        // cold-build hash-map regrowth and rehashing.
        const live = doc.liveNodeCount();
        if (live > 0) {
            try self.node_boxes.ensureTotalCapacity(self.allocator, @intCast(@min(live, std.math.maxInt(u32))));
        }

        const allocator = self.arena.allocator();
        const root_elem = try allocator.create(ElementLayoutBox);
        root_elem.* = .{
            .base = .{ .bits = .{ .kind = .initial_containing_block } },
            .style = rootStyle(),
        };
        const root = &root_elem.base;
        self.root = root;

        if (doc.root) |dom_root| {
            const element = dom_root.asElement();
            const computed = elementStyle(&root_elem.style, dom_root, element);
            switch (computed.display) {
                .none => {},
                .contents => {
                    var run = BoxRun{};
                    const child_delta = style_mod.paintInherit(.{}, computed);
                    try collectChildren(self, root, dom_root, &run, &computed, child_delta, true);
                },
                else => {
                    const element_box = try createElementBox(self, root, dom_root, element, &computed, .{});
                    root.appendChild(element_box);
                    try populateBox(self, element_box, dom_root, element, &computed, .{});
                    if (computed.display == .list_item) try deriveListMarkers(self, root);
                },
            }
        }

        self.needs_rebuild = false;
        self.needs_layout = true;
    }
};

const CellClip = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    inline fn fromRect(rect: style_mod.Rect) CellClip {
        return .{
            .left = rect.x.round(),
            .top = rect.y.round(),
            .right = rect.right().round(),
            .bottom = rect.bottom().round(),
        };
    }

    inline fn isEmpty(self: CellClip) bool {
        return self.left >= self.right or self.top >= self.bottom;
    }

    inline fn contains(self: CellClip, cell_x: i32, cell_y: i32) bool {
        return cell_x >= self.left and cell_x < self.right and
            cell_y >= self.top and cell_y < self.bottom;
    }

    inline fn intersectRect(self: CellClip, rect: style_mod.Rect) CellClip {
        return .{
            .left = @max(self.left, rect.x.round()),
            .top = @max(self.top, rect.y.round()),
            .right = @min(self.right, rect.right().round()),
            .bottom = @min(self.bottom, rect.bottom().round()),
        };
    }
};

const HitCache = struct {
    const grid_build_threshold: u8 = 3;
    const max_grid_cells: usize = 65_536;

    last_valid: bool = false,
    last_x: i32 = 0,
    last_y: i32 = 0,
    last_box: ?*const LayoutBox = null,
    misses_since_invalidate: u8 = 0,
    grid_valid: bool = false,
    grid_cols: usize = 0,
    grid_rows: usize = 0,
    grid: []?*const LayoutBox = &.{},

    fn deinit(self: *HitCache, allocator: std.mem.Allocator) void {
        if (self.grid.len != 0) allocator.free(self.grid);
        self.* = .{};
    }

    inline fn invalidate(self: *HitCache) void {
        self.last_valid = false;
        self.grid_valid = false;
        self.misses_since_invalidate = 0;
    }

    inline fn lookup(self: *const HitCache, cell_x: i32, cell_y: i32) ??*const LayoutBox {
        if (self.grid_valid) {
            if (cell_x < 0 or cell_y < 0) return @as(?*const LayoutBox, null);
            const ux: usize = @intCast(cell_x);
            const uy: usize = @intCast(cell_y);
            if (ux >= self.grid_cols or uy >= self.grid_rows) return @as(?*const LayoutBox, null);
            return self.grid[uy * self.grid_cols + ux];
        }
        if (self.last_valid and self.last_x == cell_x and self.last_y == cell_y) {
            return self.last_box;
        }
        return null;
    }

    inline fn recordLast(self: *HitCache, cell_x: i32, cell_y: i32, hit: ?*const LayoutBox) void {
        self.last_valid = true;
        self.last_x = cell_x;
        self.last_y = cell_y;
        self.last_box = hit;
        if (self.misses_since_invalidate < std.math.maxInt(u8)) {
            self.misses_since_invalidate += 1;
        }
    }

    fn buildGrid(self: *HitCache, tree: *const BoxTree, cols: usize, rows: usize, root_clip: CellClip) bool {
        const total = std.math.mul(usize, cols, rows) catch return false;
        if (total == 0 or total > max_grid_cells) return false;
        if (self.grid.len < total) {
            const next = tree.allocator.alloc(?*const LayoutBox, total) catch return false;
            if (self.grid.len != 0) tree.allocator.free(self.grid);
            self.grid = next;
        }
        const cells = self.grid[0..total];
        @memset(cells, null);
        rasterizeHitBox(tree, tree.root, root_clip, cells, cols);
        self.grid_cols = cols;
        self.grid_rows = rows;
        self.grid_valid = true;
        self.last_valid = false;
        return true;
    }

    fn fillRect(cells: []?*const LayoutBox, cols: usize, clip: CellClip, rect: style_mod.Rect, value: *const LayoutBox) void {
        const region = clip.intersectRect(rect);
        if (region.isEmpty()) return;
        const x0: usize = @intCast(region.left);
        const x1: usize = @intCast(region.right);
        const y0: usize = @intCast(region.top);
        const y1: usize = @intCast(region.bottom);
        for (y0..y1) |row| {
            @memset(cells[row * cols + x0 .. row * cols + x1], value);
        }
    }

    fn rasterizeHitBox(
        tree: *const BoxTree,
        current: *const LayoutBox,
        clip: CellClip,
        cells: []?*const LayoutBox,
        cols: usize,
    ) void {
        switch (current.kind()) {
            .text => {
                if (current.owner == null or !current.bits.text_pointer_events) return;
                if (clip.intersectRect(current.rect).isEmpty()) return;
                if (current.bits.has_text_layout) {
                    const shapes = tree.fragmentShapesFor(current);
                    for (current.asTextConst().text_fragments, 0..) |fragment, idx| {
                        const h = if (idx < shapes.len) shapes[idx].height else Unit.one;
                        fillRect(cells, cols, clip, .{
                            .x = fragment.x,
                            .y = fragment.y,
                            .w = fragment.width,
                            .h = h,
                        }, current);
                    }
                    return;
                }
                fillRect(cells, cols, clip, current.rect, current);
            },
            .initial_containing_block, .element, .anonymous_inline, .anonymous_flex_item => {
                const elem = current.asElementConst();
                if (current.kind() == .element and elem.style.display == .none) return;
                if (tree.overflow_bounds_valid) {
                    if (clip.intersectRect(tree.subtreeRect(current)).isEmpty()) return;
                } else if (elem.style.overflow != .visible) {
                    if (clip.intersectRect(current.rect).isEmpty()) return;
                }

                if (current.owner) |owner| {
                    if (current.kind() == .element and elem.style.pointer_events != .none and owner.pointerEvents()) {
                        if (elem.inline_fragments.len > 0) {
                            for (elem.inline_fragments) |fragment| {
                                fillRect(cells, cols, clip, .{
                                    .x = fragment.x,
                                    .y = fragment.y,
                                    .w = fragment.w,
                                    .h = fragment.h,
                                }, current);
                            }
                        } else {
                            fillRect(cells, cols, clip, current.rect, current);
                        }
                    }
                }

                const child_clip = switch (elem.style.overflow) {
                    .visible => clip,
                    .hidden, .clip => clip.intersectRect(elem.padding_rect),
                };
                if (child_clip.isEmpty()) return;

                if (tree.paintOrderOverride(current)) |order| {
                    for (order) |child| {
                        rasterizeHitBox(tree, child, child_clip, cells, cols);
                    }
                } else {
                    var child = elem.first_child;
                    while (child) |c| : (child = c.next) {
                        rasterizeHitBox(tree, c, child_clip, cells, cols);
                    }
                }
            },
        }
    }
};

inline fn rectContainsRect(outer: style_mod.Rect, inner: style_mod.Rect) bool {
    if (inner.isEmpty()) return true;
    if (outer.isEmpty()) return false;
    return inner.x.raw >= outer.x.raw and
        inner.y.raw >= outer.y.raw and
        inner.right().raw <= outer.right().raw and
        inner.bottom().raw <= outer.bottom().raw;
}

inline fn cellRectContains(rect: style_mod.Rect, cell_x: i32, cell_y: i32) bool {
    // Hit the same cells paint covers, including a half-cell edge rounded up.
    return cell_x >= rect.x.round() and cell_x < rect.right().round() and
        cell_y >= rect.y.round() and cell_y < rect.bottom().round();
}

fn hitTestBoxAt(tree: *const BoxTree, current: *const LayoutBox, cell_x: i32, cell_y: i32, clip: CellClip) ?*const LayoutBox {
    switch (current.kind()) {
        .text => {
            if (current.owner == null or !current.bits.text_pointer_events) return null;
            if (!cellRectContains(current.rect, cell_x, cell_y)) return null;
            if (current.bits.has_text_layout) {
                const shapes = tree.fragmentShapesFor(current);
                for (current.asTextConst().text_fragments, 0..) |fragment, idx| {
                    const h = if (idx < shapes.len) shapes[idx].height else Unit.one;
                    if (cellRectContains(.{
                        .x = fragment.x,
                        .y = fragment.y,
                        .w = fragment.width,
                        .h = h,
                    }, cell_x, cell_y)) return current;
                }
                return null;
            }
            return current;
        },
        .initial_containing_block, .element, .anonymous_inline, .anonymous_flex_item => {
            const elem = current.asElementConst();
            if (current.kind() == .element and elem.style.display == .none) return null;
            if (tree.overflow_bounds_valid) {
                if (!cellRectContains(tree.subtreeRect(current), cell_x, cell_y)) return null;
            } else if (elem.style.overflow != .visible) {
                if (!cellRectContains(current.rect, cell_x, cell_y)) return null;
            }

            const descend_children = switch (elem.style.overflow) {
                .visible => true,
                .hidden, .clip => cellRectContains(elem.padding_rect, cell_x, cell_y),
            };
            if (descend_children) {
                const child_clip = switch (elem.style.overflow) {
                    .visible => clip,
                    .hidden, .clip => clip.intersectRect(elem.padding_rect),
                };
                if (tree.paintOrderOverride(current)) |order| {
                    var index = order.len;
                    while (index > 0) {
                        index -= 1;
                        if (hitTestBoxAt(tree, order[index], cell_x, cell_y, child_clip)) |hit| {
                            return hit;
                        }
                    }
                } else {
                    var child = current.lastChild();
                    while (child) |c| : (child = c.previousSibling()) {
                        if (hitTestBoxAt(tree, c, cell_x, cell_y, child_clip)) |hit| {
                            return hit;
                        }
                    }
                }
            }

            if (current.owner) |owner| {
                if (current.kind() == .element and elem.style.pointer_events != .none and owner.pointerEvents()) {
                    if (elem.inline_fragments.len > 0) {
                        for (elem.inline_fragments) |fragment| {
                            if (cellRectContains(.{
                                .x = fragment.x,
                                .y = fragment.y,
                                .w = fragment.w,
                                .h = fragment.h,
                            }, cell_x, cell_y)) return current;
                        }
                    } else if (cellRectContains(current.rect, cell_x, cell_y)) {
                        return current;
                    }
                }
            }
            return null;
        },
    }
}

fn elementForNode(node: *dom.Node) ?*dom.Node {
    var current: ?*dom.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate.isElement()) return candidate;
    }
    return null;
}

fn rootStyle() style_mod.ComputedStyle {
    var s = style_mod.ComputedStyle{
        .position = .absolute,
    };
    s.dims.set(.left, .{ .cells = Unit.zero });
    s.dims.set(.top, .{ .cells = Unit.zero });
    s.dims.set(.width, .{ .percent = 100 });
    s.dims.set(.height, .{ .percent = 100 });
    return s;
}

/// Resolves one element's declaration against the inherited computed style.
fn elementStyle(
    inherited: *const style_mod.ComputedStyle,
    node: *dom.Node,
    element: *dom.Element,
) style_mod.ComputedStyle {
    var computed = node.resolveStyle(inherited, element);
    // CSS Display blockifies out-of-flow boxes: an absolutely positioned span
    // establishes a block formatting context for its inline content, so its
    // text children form one inline run instead of one block per text node.
    if (computed.position == .absolute or computed.position == .fixed) {
        computed.display = blockify(computed.display);
    }
    return computed;
}

/// CSS Display §2.7 blockification: an inline-level box that becomes a flex or
/// grid item (and an out-of-flow inline box) is laid out as a block container,
/// so its text and inline children form one inline formatting context.
fn blockify(display: style_mod.Display) style_mod.Display {
    return switch (display) {
        .inline_ => .block,
        .inline_block => .block,
        .inline_flex => .flex,
        else => display,
    };
}

fn removeBoxMappings(tree: *BoxTree, box: *LayoutBox) void {
    // A DOM node is only mapped to its current box. Retained parts recycle DOM
    // nodes before the owning line rebuilds, so an about-to-be-dropped box can
    // name a node that already belongs to a different box; removing that entry
    // would strand the newer box in the tree without a mapping.
    if (box.owner) |owner| {
        if (tree.node_boxes.get(owner)) |mapped| {
            if (mapped == box) {
                _ = tree.node_boxes.remove(owner);
                owner.release();
            }
        }
    }
    if (box.bits.has_image) {
        _ = tree.images.remove(box);
        box.bits.has_image = false;
    }
    if (box.bits.has_paint_delta) {
        _ = tree.paint_deltas.remove(box);
        box.bits.has_paint_delta = false;
    }
    if (box.bits.has_cell_border) {
        _ = tree.cell_border_edges.remove(box);
        box.bits.has_cell_border = false;
    }
    if (box.bits.has_decoration_fragments) {
        _ = tree.decoration_fragments.remove(box);
        box.bits.has_decoration_fragments = false;
    }
    if (box.bits.has_shaped_fragments) {
        _ = tree.shaped_fragments.remove(box);
        box.bits.has_shaped_fragments = false;
    }
    if (box.bits.has_overflow_bounds) {
        _ = tree.overflow_bounds.remove(box);
        box.bits.has_overflow_bounds = false;
    }
    if (box.bits.has_paint_order) {
        _ = tree.paint_children.remove(box);
        box.bits.has_paint_order = false;
    }
    if (box.bits.has_list_marker) {
        _ = tree.list_markers.remove(box);
        box.bits.has_list_marker = false;
    }
    if (box.bits.has_line_ellipses) {
        _ = tree.line_ellipses.remove(box);
        box.bits.has_line_ellipses = false;
    }
    var child = box.firstChild();
    while (child) |c| {
        const next = c.next;
        removeBoxMappings(tree, c);
        child = next;
    }
    if (box.isText()) {
        box.next = tree.free_texts;
        tree.free_texts = box;
    } else {
        box.next = tree.free_elements;
        tree.free_elements = box;
    }
}

fn invalidateIntrinsicSubtree(box: *LayoutBox) void {
    if (box.isText()) return;
    box.asElement().max_content_epoch = 0;
    var child = box.firstChild();
    while (child) |c| : (child = c.next) invalidateIntrinsicSubtree(c);
}

/// Translates a laid-out box subtree and its fragments.
pub fn shiftBox(
    box: *LayoutBox,
    line_ellipses: *const LineEllipsisMap,
    decoration_fragments: *const DecorationFragmentMap,
    dx: Unit,
    dy: Unit,
) void {
    shiftBoxWithOverflow(box, line_ellipses, decoration_fragments, null, dx, dy);
}

fn shiftBoxWithOverflow(
    box: *LayoutBox,
    line_ellipses: *const LineEllipsisMap,
    decoration_fragments: *const DecorationFragmentMap,
    overflow_bounds: ?*OverflowBoundsMap,
    dx: Unit,
    dy: Unit,
) void {
    if (dx.raw == 0 and dy.raw == 0) return;
    box.rect.x = box.rect.x.add(dx);
    box.rect.y = box.rect.y.add(dy);
    if (box.isText()) {
        for (box.asText().text_fragments) |*fragment| {
            fragment.x = fragment.x.add(dx);
            fragment.y = fragment.y.add(dy);
        }
        return;
    }
    const elem = box.asElement();
    elem.padding_rect.x = elem.padding_rect.x.add(dx);
    elem.padding_rect.y = elem.padding_rect.y.add(dy);
    elem.content_rect.x = elem.content_rect.x.add(dx);
    elem.content_rect.y = elem.content_rect.y.add(dy);
    for (elem.inline_fragments) |*fragment| {
        fragment.x = fragment.x.add(dx);
        fragment.y = fragment.y.add(dy);
    }
    if (box.bits.has_decoration_fragments) {
        if (decoration_fragments.get(box)) |frags| {
            for (frags) |*fragment| {
                fragment.x = fragment.x.add(dx);
                fragment.y = fragment.y.add(dy);
            }
        }
    }
    if (box.bits.has_line_ellipses) {
        if (line_ellipses.get(box)) |ellipses| {
            for (ellipses) |*line| {
                line.x = line.x.add(dx);
                line.y = line.y.add(dy);
                line.text_y = line.text_y.add(dy);
            }
        }
    }
    if (box.bits.has_overflow_bounds) {
        if (overflow_bounds) |map| {
            if (map.getPtr(box)) |bounds| {
                bounds.x = bounds.x.add(dx);
                bounds.y = bounds.y.add(dy);
            }
        }
    }
    var child = elem.first_child;
    while (child) |c| : (child = c.next) shiftBoxWithOverflow(c, line_ellipses, decoration_fragments, overflow_bounds, dx, dy);
}

/// Re-resolves the inherited pointer after an in-place style update. Anonymous
/// and text boxes have no declaration of their own; only a principal element
/// box keeps its computed `style.pointer`.
fn resolvePointers(box: *LayoutBox, inherited: style_mod.Pointer) void {
    const p = if (box.kind() == .element) box.styleConst().pointer else inherited;
    box.setPointer(p);
    var child = box.firstChild();
    while (child) |c| : (child = c.next) resolvePointers(c, p);
}

fn markOutOfFlowUp(start: ?*LayoutBox) void {
    var cur = start;
    while (cur) |b| : (cur = b.parent) {
        if (b.bits.has_out_of_flow_descendant) break;
        b.bits.has_out_of_flow_descendant = true;
    }
}

fn createElementBox(
    tree: *BoxTree,
    parent: *LayoutBox,
    node: *dom.Node,
    element: *dom.Element,
    computed: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
) !*LayoutBox {
    const resolved = elementImage(node, element);
    const elem_box = try tree.allocElementBox();
    elem_box.* = .{
        .base = .{
            .parent = parent,
            .owner = node,
            .bits = .{
                .kind = .element,
                .pointer = computed.pointer,
            },
        },
        .style = computed.*,
    };
    const box = &elem_box.base;
    if (computed.position == .absolute or computed.position == .fixed) {
        markOutOfFlowUp(parent);
    }
    if (!std.meta.eql(paint_delta, style_mod.PaintStyle{})) {
        try tree.setPaintDeltaFor(box, paint_delta);
    }
    if (resolved) |img| {
        try tree.setImageFor(box, img);
    }
    if (tree.cell_borders) {
        // Keep the requested border for paint, but take it out of the box model
        // so the border line sits on the box edge without reserving a cell.
        try tree.setCellBorderFor(box, style_mod.borderWidthsPtr(computed));
        elem_box.style.border = .{};
    }
    try tree.mapBox(node, box);
    return box;
}

/// The replaced content an element renders, if any. Only `img` is replaced.
/// Explicit `setImage` payloads win; otherwise the document's image store
/// resolves the element's `src` key, and the runtime's cell size turns the
/// decoded pixel size into the intrinsic cell grid.
fn elementImage(node: *dom.Node, _: *const dom.Element) ?BoxImage {
    if (node.tag() != .img) return null;
    if (node.imageContent()) |image| {
        return .{ .image = image };
    }
    const key = node.imageKey() orelse return null;
    const doc = node.ownerDocument();
    const loaded = doc.images.entryForKey(key) orelse return null;
    const size = doc.images.intrinsicSize(loaded) orelse return null;
    return .{
        .image = .{ .image_id = loaded.image_id, .width = size.width.snap(), .height = size.height.snap() },
        .entry = loaded,
        .intrinsic = size,
    };
}

fn createTextBox(
    tree: *BoxTree,
    parent: *LayoutBox,
    node: *dom.Node,
    text: *dom.Text,
    inherited: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
) !*LayoutBox {
    const resolved = style_mod.TextStyle.resolveFlow(style_mod.TextStyle.fromComputed(inherited.*), node.textFlow());
    const text_box = try tree.allocTextBox();
    text_box.* = .{
        .base = .{
            .parent = parent,
            .owner = node,
            .bits = .{
                .kind = .text,
                .pointer = inherited.pointer,
                .text_pointer_events = inherited.pointer_events != .none,
                .white_space = resolved.white_space,
                .word_break = resolved.word_break,
                .overflow_wrap = resolved.overflow_wrap,
                .text_align = resolved.text_align,
            },
        },
        .text = node.textData(),
        .paint_ref = text.paint_ref,
    };
    const box = &text_box.base;
    if (!std.meta.eql(paint_delta, style_mod.PaintStyle{})) {
        try tree.setPaintDeltaFor(box, paint_delta);
    }
    try tree.mapBox(node, box);
    return box;
}

fn parentIsFlex(parent: *const LayoutBox) bool {
    const d = parent.styleConst().display;
    return d == .flex or d == .inline_flex;
}

/// Derive counters in tree order before flex ordering. Hidden items have
/// no box. Nested lists resolve independently when their children are built.
fn deriveListMarkers(tree: *BoxTree, parent: *LayoutBox) !void {
    const allocator = tree.arena.allocator();
    const owner = parent.owner;
    const ordered = owner != null and owner.?.tag() == .ol;
    const reversed = ordered and owner.?.getAttribute("reversed") != null;
    var depth: usize = 0;
    var ancestor = parent.parent;
    while (ancestor) |outer| : (ancestor = outer.parent) {
        if (outer.owner) |node| switch (node.tag()) {
            .ul, .ol => depth += 1,
            else => {},
        };
    }
    var count: usize = 0;
    if (reversed) {
        var c = parent.firstChild();
        while (c) |child| : (c = child.next) {
            if (!child.isText() and child.styleConst().display == .list_item) count += 1;
        }
    }
    const start = if (ordered) list.integer(owner.?.getAttribute("start")) else null;
    var counter = list.Counter.init(start, reversed, count);
    var gutter: usize = 0;
    var c = parent.firstChild();
    while (c) |child| : (c = child.next) {
        if (child.isText() or child.styleConst().display != .list_item) continue;
        const item = child.owner.?;
        const ordinal = item.listOrdinal() orelse list.Ordinal{
            .number = if (ordered) counter.next(list.integer(item.getAttribute("value"))) else null,
            .depth = depth,
            .gutter = 0,
        };
        const label = try list.marker(allocator, ordinal.number, ordinal.depth);
        const width = item.ownerDocument().measureText(label);
        try tree.list_markers.put(allocator, child, .{ .text = label, .width = Unit.fromUsize(width) });
        child.bits.has_list_marker = true;
        gutter = @max(gutter, width, ordinal.gutter);
    }
    c = parent.firstChild();
    while (c) |child| : (c = child.next) {
        const marker = tree.list_markers.getPtr(child) orelse continue;
        const item_gutter = if (child.owner.?.listOrdinal()) |o| @max(o.gutter, marker.width.snap()) else gutter;
        marker.text = try list.alignMarker(allocator, marker.text, marker.width.snap(), item_gutter);
        const doc = child.owner.?.ownerDocument();
        marker.width = if (doc.viewport.mode == .gui)
            doc.viewport.cell_width.mulUsize(item_gutter)
        else
            Unit.fromUsize(item_gutter);
        child.stylePtr().padding.left = child.stylePtr().padding.left.add(marker.width);
    }
}

fn sortFlexChildren(tree: *BoxTree, parent: *LayoutBox) !void {
    const first = parent.firstChild() orelse return;
    var sorted = true;
    var count: usize = 1;
    var prev_order = first.styleConst().order;
    var cur = first.next;
    while (cur) |child| : (cur = child.next) {
        const order = child.styleConst().order;
        if (order < prev_order) sorted = false;
        prev_order = order;
        count += 1;
    }
    if (sorted or count <= 1) return;

    const allocator = tree.arena.allocator();
    const items = try allocator.alloc(*LayoutBox, count);
    var i: usize = 0;
    var c: ?*LayoutBox = first;
    while (c) |child| : (c = child.next) {
        items[i] = child;
        i += 1;
    }
    std.mem.sort(*LayoutBox, items, {}, flexOrderLessThan);
    parent.clearChildren();
    for (items) |child| parent.appendChild(child);
}

fn collectChildren(
    tree: *BoxTree,
    parent: *LayoutBox,
    dom_parent: *dom.Node,
    run: *BoxRun,
    inherited: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
    flush_at_end: bool,
) std.mem.Allocator.Error!void {
    const flex = parentIsFlex(parent);
    var has_list_items = false;
    // An inline element (`display: inline`) already participates in its
    // enclosing inline formatting context; its inline/text children do not
    // need an extra `anonymous_inline` wrapper.
    const inline_parent = parent.kind() == .element and parent.styleConst().display == .inline_;
    // Hoist closed `<details>` check once per parent instead of per child.
    const closed_details = dom_parent.isTag(.details) and dom_parent.getAttribute("open") == null;

    var child = dom_parent.firstChild();
    while (child) |node| : (child = node.next) {
        if (closed_details and !node.isSummary()) continue;
        switch (node.kind()) {
            .text => {
                const box = try createTextBox(tree, parent, node, node.asText(), inherited, paint_delta);
                if (inline_parent) {
                    parent.appendChild(box);
                } else {
                    run.append(box);
                }
            },
            .element => {
                const element = node.asElement();
                const computed = elementStyle(inherited, node, element);
                switch (computed.display) {
                    .none => continue,
                    .contents => {
                        const child_delta = style_mod.paintInherit(paint_delta, computed);
                        try collectChildren(tree, parent, node, run, &computed, child_delta, false);
                    },
                    .inline_, .inline_block, .inline_flex => {
                        if (flex or inline_parent) {
                            // Every in-flow element child of a flex container
                            // is its own flex item. Blockify the item so its
                            // inline children build one inline formatting
                            // context instead of one block per child; inline
                            // children of an inline element attach directly.
                            if (flex) try flushRun(tree, parent, run, inherited);
                            var item_computed = computed;
                            if (flex) item_computed.display = blockify(computed.display);
                            const box = try createElementBox(tree, parent, node, element, &item_computed, paint_delta);
                            parent.appendChild(box);
                            try populateBox(tree, box, node, element, &item_computed, paint_delta);
                        } else {
                            const box = try createElementBox(tree, parent, node, element, &computed, paint_delta);
                            run.append(box);
                            try populateBox(tree, box, node, element, &computed, paint_delta);
                        }
                    },
                    .block, .list_item, .table, .table_row_group, .table_row, .table_cell, .flex => {
                        if (computed.display == .list_item) has_list_items = true;
                        try flushRun(tree, parent, run, inherited);
                        const box = try createElementBox(tree, parent, node, element, &computed, paint_delta);
                        parent.appendChild(box);
                        try populateBox(tree, box, node, element, &computed, paint_delta);
                    },
                }
            },
        }
    }

    if (flush_at_end) try flushRun(tree, parent, run, inherited);
    if (flush_at_end and (has_list_items or dom_parent.tag() == .ul or dom_parent.tag() == .ol))
        try deriveListMarkers(tree, parent);

    // CSS `order` reorders flex items for layout, painting and hit testing.
    // The sort is stable, so equal orders keep document order.
    if (flex) try sortFlexChildren(tree, parent);
    if (flush_at_end) try tree.updatePaintOrder(parent);
}

/// Creates the box children of one principal element box. An `img` is a void
/// replaced element: with a usable image it paints its content and has no box
/// children, and without one it holds a single synthesized text box for its
/// `alt` attribute (a browser renders the alt text of a broken image). A
/// `spinner` is also void and has no box children. Every other element derives
/// boxes from its DOM children.
fn populateBox(
    tree: *BoxTree,
    box: *LayoutBox,
    node: *dom.Node,
    _: *dom.Element,
    computed: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
) std.mem.Allocator.Error!void {
    const el_tag = node.tag();
    if (el_tag == .img) {
        if (box.bits.has_image) return;
        const alt = node.altText();
        if (alt.len > 0) try appendAltTextBox(tree, box, alt, computed, paint_delta);
        return;
    }
    if (el_tag == .spinner) return;
    if (el_tag == .br) {
        var newline = computed.*;
        newline.white_space = .pre_wrap;
        try appendAltTextBox(tree, box, "\n", &newline, paint_delta);
        return;
    }
    if (el_tag == .q and node.quoteEdges().start) try appendAltTextBox(tree, box, dom.open_quote, computed, paint_delta);
    var sub_run = BoxRun{};
    if (node.firstChild() != null) try collectChildren(tree, box, node, &sub_run, computed, paint_delta, true);
    if (el_tag == .q and node.quoteEdges().end) try appendAltTextBox(tree, box, dom.close_quote, computed, paint_delta);
}

/// The alt-text fallback has no DOM node of its own (browsers do not expose alt
/// text in the tree), so the box is ownerless. Painting, measuring and line
/// breaking treat it as ordinary text inherited from the `img` element; hits
/// retarget to the element box, exactly as a hit on a text node does.
fn appendAltTextBox(
    tree: *BoxTree,
    parent: *LayoutBox,
    text: []const u8,
    inherited: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
) std.mem.Allocator.Error!void {
    const resolved = style_mod.TextStyle.fromComputed(inherited.*);
    const text_box = try tree.allocTextBox();
    text_box.* = .{
        .base = .{
            .parent = parent,
            .bits = .{
                .kind = .text,
                .pointer = inherited.pointer,
                .text_pointer_events = inherited.pointer_events != .none,
                .white_space = resolved.white_space,
                .word_break = resolved.word_break,
                .overflow_wrap = resolved.overflow_wrap,
                .text_align = resolved.text_align,
            },
        },
        .text = text,
    };
    const box = &text_box.base;
    if (!std.meta.eql(paint_delta, style_mod.PaintStyle{})) {
        try tree.setPaintDeltaFor(box, paint_delta);
    }
    parent.appendChild(box);
}

fn flexOrderLessThan(_: void, a: *LayoutBox, b: *LayoutBox) bool {
    return a.styleConst().order < b.styleConst().order;
}

fn flushRun(
    tree: *BoxTree,
    parent: *LayoutBox,
    run: *BoxRun,
    style_base: *const style_mod.ComputedStyle,
) !void {
    if (run.isEmpty()) return;
    const flex = parentIsFlex(parent);

    var style = style_base.*;
    style.position = .static;
    style.dims = .{};
    style.background = null;
    style.paint_flags.background_pattern = .none;
    style.overflow = .visible;
    style.text_overflow = .clip;
    style.z_index = 0;
    style.margin = .{};
    style.padding = .{};
    style.border = .{};
    style.border_style = .none;
    style.border_color = null;
    style.border_radius = .{};
    style.translate_x = Unit.zero;
    style.translate_y = Unit.zero;
    style.opacity = 1.0;
    style.box_shadow = .{};
    style.display = if (flex) .block else .inline_;
    // Flex properties are not inherited; an anonymous box is not a flex
    // container and an anonymous flex item has no order of its own.
    style.flex_direction = .row;
    style.flex_wrap = .nowrap;
    style.justify_content = .flex_start;
    style.align_items = .stretch;
    style.align_self = .auto;
    style.align_content = .stretch;
    style.flex_grow = 0;
    style.flex_shrink = 1;
    style.order = 0;
    style.gap = .{};

    const elem_box = try tree.allocElementBox();
    elem_box.* = .{
        .base = .{
            .parent = parent,
            .bits = .{
                .kind = if (flex) .anonymous_flex_item else .anonymous_inline,
                .pointer = parent.pointer(),
            },
        },
        .style = style,
    };
    const box = &elem_box.base;
    var has_oof = false;
    var check = run.first;
    while (check) |c| : (check = c.next) {
        if (!c.isText()) {
            const p = c.styleConst().position;
            if (p == .absolute or p == .fixed or c.bits.has_out_of_flow_descendant) {
                has_oof = true;
                break;
            }
        }
    }
    if (flex) {
        // A flex item is a block container. Its bare text run is one inline
        // formatting context, so wrap the run in an anonymous inline box the
        // same way a block container does; the block layout then lays the run
        // out as one line instead of one line per text node. Intrinsic width
        // follows from the anonymous inline box's summed run.
        const inline_elem = try tree.allocElementBox();
        var inline_style = style;
        inline_style.display = .inline_;
        inline_elem.* = .{
            .base = .{
                .parent = box,
                .bits = .{
                    .kind = .anonymous_inline,
                    .pointer = parent.pointer(),
                    .has_out_of_flow_descendant = has_oof,
                },
            },
            .style = inline_style,
        };
        const inline_box = &inline_elem.base;
        run.takeInto(inline_box);
        box.appendChild(inline_box);
        if (has_oof) {
            box.bits.has_out_of_flow_descendant = true;
            markOutOfFlowUp(parent);
        }
    } else {
        run.takeInto(box);
        if (has_oof) {
            box.bits.has_out_of_flow_descendant = true;
            markOutOfFlowUp(parent);
        }
    }
    parent.appendChild(box);
}

fn onReset(context: *anyopaque) void {
    const tree: *BoxTree = @ptrCast(@alignCast(context));
    tree.invalidateHitCache();
    tree.releaseNodeMappings();
    tree.markFullRebuild();
}

fn onHitTestInvalidated(context: *anyopaque) void {
    const tree: *BoxTree = @ptrCast(@alignCast(context));
    tree.invalidateHitCache();
}

fn onMutation(context: *anyopaque, _: *dom.Node, kind: dom.MutationKind) void {
    const tree: *BoxTree = @ptrCast(@alignCast(context));
    if (!tree.auto_invalidate) return;
    tree.invalidateHitCache();
    switch (kind) {
        .tree => {
            tree.needs_rebuild = true;
            tree.needs_layout = true;
        },
        // Boxes copy the direct style and the text data when they are built.
        // An in-place update would have to refresh principal, anonymous and
        // text boxes alike (and `display` changes the box shape), so the POC
        // rebuilds the derived tree and relayouts.
        .style, .text => {
            tree.needs_rebuild = true;
            tree.needs_layout = true;
        },
    }
}
