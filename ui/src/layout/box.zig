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
//! - one principal box per element that generates a box,
//! - anonymous inline boxes for contiguous inline content,
//! - anonymous flex-item boxes for bare text in a flex container,
//! - one text box per text node.
//!
//! `img` is the one replaced element: its principal box carries the resolved
//! image and lays out atomically with the image's intrinsic size. Without an
//! image it instead holds one ownerless text box for the element's `alt`
//! attribute, mirroring a browser's alt-text fallback for a broken image.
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

pub const Kind = enum {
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

pub const ListMarker = struct {
    text: []const u8,
    width: Unit,
    line_offset: Unit = Unit.zero,
};

pub const LayoutBox = struct {
    kind: Kind,
    /// The DOM element/text node this box was generated from. Null for the
    /// viewport and anonymous boxes.
    owner: ?*dom.Node = null,
    style: style_mod.ComputedStyle = .{},
    /// Inherited paint declarations from style-only `display: contents`
    /// ancestors. The painter applies this before the box's own declaration.
    paint_delta: style_mod.PaintStyle = .{},
    /// Inherited mouse pointer shape, resolved from the direct styles on the
    /// way down the box tree (CSS `cursor` inheritance). Text and anonymous
    /// boxes carry the container's computed value.
    pointer: style_mod.Pointer = .default,
    parent: ?*LayoutBox = null,
    children: std.ArrayList(*LayoutBox) = .empty,

    /// Border box.
    rect: style_mod.Rect = .{},
    /// Border box inset by the border widths.
    padding_rect: style_mod.Rect = .{},
    /// Border widths to paint when the terminal supports cell borders. In that
    /// mode `style.border` is zeroed during box derivation, so the border does
    /// not consume layout cells; this copy keeps the requested edges and
    /// widths for the painter.
    cell_border: style_mod.Edges = .{},
    /// Padding box inset by the padding: the content box.
    content_rect: style_mod.Rect = .{},
    /// Paint payload for a `.text` box (elements use `style`).
    paint: style_mod.PaintStyle = .{},
    /// Shared paint style from the editor's class cache.
    paint_ref: ?*const style_mod.PaintStyle = null,
    /// Replaced content copied from an `img` element's `Image` payload. A box
    /// with replaced content lays out as one atomic item with the image's
    /// intrinsic cell size and has no children; without it, an `img` box holds
    /// one synthesized text box for its `alt` attribute.
    image: ?dom.Image = null,
    /// The loaded source behind `image` when it came from `Node.setSrc`
    /// instead of `Node.setImage`. The painter uploads it and declares the
    /// terminal placement for the box's rendered grid.
    image_entry: ?*image_loader.Entry = null,
    /// Text content for a `.text` box.
    text: ?[]const u8 = null,
    /// Painted line fragments for a `.text` box. Populated by the layout pass
    /// that places the box; empty means "paint the whole text at `rect`".
    text_fragments: []TextFragment = &.{},
    /// Whether the layout pass has computed `text_fragments` for this text box
    /// (an empty slice then means the text paints nothing).
    has_text_layout: bool = false,
    /// Per-line border boxes for a fragmented non-atomic inline element.
    inline_fragments: []InlineFragment = &.{},
    /// Set when this box or something it contains needs layout. The current
    /// pass solves the whole tree but clears the bits at the end, so the flag
    /// is ready for the incremental pass.
    needs_layout: bool = true,
    /// Cached max-content width of the box's flow content. The epoch records
    /// whether the value has been computed. The value is independent of
    /// the containing block (percentages resolve as auto), so it survives
    /// solves and resizes and only changes when this box or an ancestor's
    /// style/text/structure changes.
    max_content_width: Unit = Unit.zero,
    max_content_epoch: u32 = 0,

    /// Keep text flow in the computed style only. Anonymous runs take their
    /// text defaults from the containing box, even across display: contents.
    pub fn textStyle(self: *const LayoutBox) style_mod.TextStyle {
        var source = self;
        while (source.kind == .anonymous_inline or source.kind == .anonymous_flex_item) {
            source = source.parent orelse break;
        }
        return style_mod.TextStyle.fromComputed(source.style);
    }

    pub fn displayInline(self: *const LayoutBox) bool {
        return switch (self.kind) {
            .element => self.style.display == .inline_,
            .anonymous_inline => true,
            else => false,
        };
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
    paint_children: std.AutoHashMapUnmanaged(*const LayoutBox, []*LayoutBox) = .empty,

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

    pub fn paintOrder(self: *const BoxTree, parent: *const LayoutBox) []const *LayoutBox {
        if (self.paint_children.count() != 0) {
            if (self.paint_children.get(parent)) |order| return order;
        }
        return parent.children.items;
    }

    fn stackLevel(child: *const LayoutBox) i32 {
        if (child.style.position == .static and (child.parent == null or child.parent.?.style.display != .flex)) return 0;
        return child.style.z_index;
    }

    fn paintsBefore(_: void, first: *LayoutBox, second: *LayoutBox) bool {
        return stackLevel(first) < stackLevel(second);
    }

    fn updatePaintOrder(self: *BoxTree, parent: *LayoutBox) !void {
        const allocator = self.arena.allocator();
        const children = parent.children.items;
        if (std.sort.isSorted(*LayoutBox, children, {}, paintsBefore)) {
            if (self.paint_children.count() != 0) _ = self.paint_children.remove(parent);
            return;
        }
        const order = if (self.paint_children.get(parent)) |prior|
            if (prior.len == children.len) prior else try allocator.alloc(*LayoutBox, children.len)
        else
            try allocator.alloc(*LayoutBox, children.len);
        @memcpy(order, children);
        std.mem.sort(*LayoutBox, order, {}, paintsBefore);
        try self.paint_children.put(allocator, parent, order);
    }

    pub fn init(allocator: std.mem.Allocator) !BoxTree {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const root = try arena.allocator().create(LayoutBox);
        root.* = .{
            .kind = .initial_containing_block,
            .style = rootStyle(),
        };
        return .{
            .allocator = allocator,
            .arena = arena,
            .scratch = std.heap.ArenaAllocator.init(allocator),
            .root = root,
        };
    }

    pub fn create(allocator: std.mem.Allocator) !*BoxTree {
        const self = try allocator.create(BoxTree);
        errdefer allocator.destroy(self);
        self.* = try init(allocator);
        return self;
    }

    pub fn deinit(self: *BoxTree) void {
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
        return .{ .context = self, .on_mutation = onMutation, .on_reset = onReset };
    }

    /// Returns a geometry provider backed by this tree's mapped boxes. Callers
    /// that install it on a `Document` must clear it (`doc.setGeometryProvider(null)`)
    /// before destroying this tree, as `Surface.deinit` does.
    pub fn geometryProvider(self: *BoxTree) dom.GeometryProvider {
        return .{ .context = self, .bounding_rect = boundingRect, .element_from_point = hitCell, .text_column_at = textColumnAt, .list_marker = listMarker };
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
            for (current.text_fragments) |fragment| {
                const dy = @abs(y.sub(fragment.y).raw);
                const local = x.sub(fragment.x);
                const offset = local.clamp(Unit.zero, fragment.width);
                const dx = @abs(local.sub(offset).raw);
                if (dy > self.dy or (dy == self.dy and dx >= self.dx)) continue;
                self.* = .{ .column = fragment.text_column.add(offset).snap(), .dy = dy, .dx = dx };
            }
            for (current.children.items) |child| {
                if (child.kind == .text or child.displayInline()) self.visit(child, x, y);
            }
        }
    };

    fn textColumnAt(context: *anyopaque, row: *const dom.Node, col: usize, line: usize) ?usize {
        const self: *const BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return null;
        const current = self.node_boxes.get(@constCast(row)) orelse return null;
        if (self.list_markers.get(current)) |marker| {
            const local = Unit.fromUsize(col).sub(current.content_rect.x);
            if (local.raw < 0 and line == current.content_rect.y.add(marker.line_offset).snap())
                return local.add(marker.width).snap();
        }
        var hit = TextHit{};
        hit.visit(current, Unit.fromUsize(col), Unit.fromUsize(line));
        return hit.column;
    }

    fn hitCell(context: *anyopaque, col: usize, row: usize) ?*dom.Node {
        const self: *BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return null;
        return self.elementFromPoint(style_mod.LayoutUnit.fromUsize(col).add(style_mod.LayoutUnit.half), style_mod.LayoutUnit.fromUsize(row).add(style_mod.LayoutUnit.half));
    }

    fn boundingRect(context: *anyopaque, node: *const dom.Node) style_mod.Rect {
        const self: *const BoxTree = @ptrCast(@alignCast(context));
        if (!self.node_generation.isCurrent()) return .{};
        const layout_box = self.node_boxes.get(@constCast(node)) orelse return .{};
        return layout_box.rect;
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
        const hit = hitTestBox(self, self.root, x, y, self.root.rect) orelse return null;
        return elementForNode(hit);
    }

    /// The computed mouse pointer shape under a viewport point, or null when no
    /// box contains it. Hit testing follows paint order and clipping exactly
    /// like `elementFromPoint`; text hits read the text box's inherited shape.
    ///
    /// The tree must have been laid out; `Window.pointerAt` does that before
    /// calling here.
    pub fn pointerAt(self: *const BoxTree, x: Unit, y: Unit) ?style_mod.Pointer {
        const hit = hitTestBox(self, self.root, x, y, self.root.rect) orelse return null;
        var node: ?*dom.Node = hit;
        while (node) |current| : (node = current.parent) {
            if (self.node_boxes.get(current)) |box| return box.pointer;
        }
        return null;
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
        while (current) |box| : (current = box.parent) box.max_content_epoch = 0;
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
        const allocator = self.arena.allocator();
        const inherited = &parent_box.style;
        const box = switch (node.kind) {
            .text => try createTextBox(self, parent_box, node, node.asText(), inherited, parent_box.paint_delta),
            .element => blk: {
                const element = node.asElement();
                const computed = elementStyle(inherited, node, element);
                switch (computed.display) {
                    .none => return null,
                    .contents => return null,
                    else => {},
                }
                const created = try createElementBox(self, parent_box, node, element, &computed, parent_box.paint_delta);
                try populateBox(self, created, node, element, &computed, parent_box.paint_delta);
                break :blk created;
            },
        };
        try parent_box.children.append(allocator, box);
        if (box.style.display == .list_item) self.markFullRebuild();
        try self.updatePaintOrder(parent_box);
        if (box.kind == .element) {
            box.needs_layout = true;
        } else {
            parent_box.needs_layout = true;
        }
        invalidateIntrinsicAncestors(parent_box);
        return box;
    }

    /// Drops the box subtree for a detached DOM node. Absolute siblings are
    /// unaffected, so this does not need a layout pass.
    pub fn removeSubtree(self: *BoxTree, node: *dom.Node) void {
        const box = self.node_boxes.get(node) orelse return;
        if (box.style.display == .list_item) self.markFullRebuild();
        if (box.parent) |parent| {
            for (parent.children.items, 0..) |child, index| {
                if (child == box) {
                    _ = parent.children.orderedRemove(index);
                    break;
                }
            }
            if (self.paint_children.getPtr(parent)) |stored| {
                const order = stored.*;
                for (order, 0..) |child, index| {
                    if (child != box) continue;
                    @memmove(order[index .. order.len - 1], order[index + 1 ..]);
                    stored.* = order[0 .. order.len - 1];
                    break;
                }
            }
            invalidateIntrinsicAncestors(parent);
        }
        removeBoxMappings(self, box);
    }

    /// Rebuilds the box children of `node` from the DOM and marks the box for
    /// a targeted layout. Used for a line whose text runs changed and for the
    /// gutter/scrollbar/status parts that update their own subtree.
    pub fn rebuildSubtree(self: *BoxTree, node: *dom.Node) !?*LayoutBox {
        const box = self.node_boxes.get(node) orelse return self.addSubtree(node);
        for (box.children.items) |child| removeBoxMappings(self, child);
        box.children.clearRetainingCapacity();
        _ = self.paint_children.remove(box);
        if (node.kind == .element) {
            const default_inherited = style_mod.ComputedStyle{};
            const inherited = if (box.parent) |parent| &parent.style else &default_inherited;
            const computed = elementStyle(inherited, node, node.asElement());
            if (box.style.display == .list_item or computed.display == .list_item) self.markFullRebuild();
            if (computed.pointer != box.pointer) resolvePointers(box, computed.pointer);
            box.style = computed;
            box.pointer = computed.pointer;
            if (elementImage(node, node.asElement())) |resolved| {
                box.image = resolved.image;
                box.image_entry = resolved.entry;
            } else {
                box.image = null;
                box.image_entry = null;
            }
            if (self.cell_borders) {
                box.cell_border = style_mod.borderWidthsPtr(&computed);
                box.style.border = .{};
            }
            try populateBox(self, box, node, node.asElement(), &computed, box.paint_delta);
            if (box.parent) |parent| try self.updatePaintOrder(parent);
        }
        box.max_content_epoch = 0;
        invalidateIntrinsicAncestors(box.parent);
        box.needs_layout = true;
        return box;
    }

    /// Shifts an existing box subtree by a cell delta without re-running text
    /// layout. Used when a retained line only moves to another row.
    pub fn translateSubtree(self: *BoxTree, node: *dom.Node, dx: Unit, dy: Unit) bool {
        const box = self.node_boxes.get(node) orelse return false;
        if (node.kind == .element) {
            const default_inherited = style_mod.ComputedStyle{};
            const inherited = if (box.parent) |parent| &parent.style else &default_inherited;
            const computed = elementStyle(inherited, node, node.asElement());
            var effective = computed;
            if (self.cell_borders) effective.border = .{};
            if (!std.meta.eql(effective, box.style)) {
                // The cached intrinsic size runs through the changed style and
                // this subtree's inherited text properties.
                box.style = effective;
                if (self.cell_borders) {
                    box.cell_border = style_mod.borderWidthsPtr(&computed);
                }
                invalidateIntrinsicSubtree(box);
                invalidateIntrinsicAncestors(box.parent);
            }
            if (computed.pointer != box.pointer) resolvePointers(box, computed.pointer);
        }
        if (dx.raw == 0 and dy.raw == 0) return true;
        shiftBox(box, &self.line_ellipses, dx, dy);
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
        _ = self.arena.reset(if (self.arena.queryCapacity() > arena_retain_limit) .free_all else .retain_capacity);

        const allocator = self.arena.allocator();
        const root = try allocator.create(LayoutBox);
        root.* = .{
            .kind = .initial_containing_block,
            .style = rootStyle(),
        };
        self.root = root;

        if (doc.root) |dom_root| {
            const element = dom_root.asElement();
            const computed = elementStyle(&root.style, dom_root, element);
            switch (computed.display) {
                .none => {},
                .contents => {
                    var run: std.ArrayList(*LayoutBox) = .empty;
                    const child_delta = style_mod.paintInherit(.{}, computed);
                    try collectChildren(self, root, dom_root, &run, &computed, child_delta, true);
                },
                else => {
                    const element_box = try createElementBox(self, root, dom_root, element, &computed, .{});
                    try root.children.append(allocator, element_box);
                    try populateBox(self, element_box, dom_root, element, &computed, .{});
                    if (computed.display == .list_item) try deriveListMarkers(self, root);
                },
            }
        }

        self.needs_rebuild = false;
        self.needs_layout = true;
    }
};

fn hitTestBox(tree: *const BoxTree, current: *const LayoutBox, x: Unit, y: Unit, clip: style_mod.Rect) ?*dom.Node {
    switch (current.kind) {
        .text => {
            if (!rectContains(clip, x, y)) return null;
            if (current.has_text_layout) {
                for (current.text_fragments) |fragment| {
                    if (rectContains(clip, x, y) and rectContains(.{
                        .x = fragment.x,
                        .y = fragment.y,
                        .w = fragment.width,
                        .h = Unit.one,
                    }, x, y)) return current.owner;
                }
                return null;
            }
            if (!rectContains(current.rect, x, y)) return null;
            return current.owner;
        },
        .initial_containing_block, .element, .anonymous_inline, .anonymous_flex_item => {
            if (current.kind == .element and current.style.display == .none) return null;
            // The inherited clip bounds everything this subtree paints.
            if (!rectContains(clip, x, y)) return null;

            const child_clip = switch (current.style.overflow) {
                .visible => clip,
                .hidden, .clip => style_mod.Rect.intersect(clip, current.padding_rect),
            };

            // Children are probed last-painted first. A child of a
            // non-clipping box may lie outside the parent's rect and still be
            // hit, so the parent's rect does not gate the descent.
            if (!child_clip.isEmpty() and rectContains(child_clip, x, y)) {
                const order = tree.paintOrder(current);
                var index = order.len;
                while (index > 0) {
                    index -= 1;
                    if (hitTestBox(tree, order[index], x, y, child_clip)) |hit| {
                        return hit;
                    }
                }
            }

            if (current.owner) |owner| {
                if (current.kind == .element and current.owner.?.asElement().pointer_events) {
                    if (current.inline_fragments.len > 0) {
                        for (current.inline_fragments) |fragment| {
                            if (rectContains(.{
                                .x = fragment.x,
                                .y = fragment.y,
                                .w = fragment.w,
                                .h = fragment.h,
                            }, x, y)) return owner;
                        }
                    } else if (rectContains(current.rect, x, y)) {
                        return owner;
                    }
                }
            }
            return null;
        },
    }
}

fn rectContains(rect: style_mod.Rect, x: Unit, y: Unit) bool {
    // Hit the same cells paint covers, including a half-cell edge rounded up.
    return x.floor() >= rect.x.round() and x.floor() < rect.right().round() and
        y.floor() >= rect.y.round() and y.floor() < rect.bottom().round();
}

fn elementForNode(node: *dom.Node) ?*dom.Node {
    var current: ?*dom.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate.isElement()) return candidate;
    }
    return null;
}

fn rootStyle() style_mod.ComputedStyle {
    return .{
        .position = .absolute,
        .left = .{ .cells = Unit.zero },
        .top = .{ .cells = Unit.zero },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    };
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
    if (tree.paint_children.count() != 0) _ = tree.paint_children.remove(box);
    if (box.style.display == .list_item) _ = tree.list_markers.remove(box);
    if (tree.line_ellipses.count() > 0) _ = tree.line_ellipses.remove(box);
    for (box.children.items) |child| removeBoxMappings(tree, child);
}

fn invalidateIntrinsicSubtree(box: *LayoutBox) void {
    box.max_content_epoch = 0;
    for (box.children.items) |child| invalidateIntrinsicSubtree(child);
}

/// Translates a laid-out box subtree and its fragments.
pub fn shiftBox(box: *LayoutBox, line_ellipses: *const LineEllipsisMap, dx: Unit, dy: Unit) void {
    if (dx.raw == 0 and dy.raw == 0) return;
    box.rect.x = box.rect.x.add(dx);
    box.rect.y = box.rect.y.add(dy);
    box.padding_rect.x = box.padding_rect.x.add(dx);
    box.padding_rect.y = box.padding_rect.y.add(dy);
    box.content_rect.x = box.content_rect.x.add(dx);
    box.content_rect.y = box.content_rect.y.add(dy);
    for (box.text_fragments) |*fragment| {
        fragment.x = fragment.x.add(dx);
        fragment.y = fragment.y.add(dy);
    }
    for (box.inline_fragments) |*fragment| {
        fragment.x = fragment.x.add(dx);
        fragment.y = fragment.y.add(dy);
    }
    if (line_ellipses.count() > 0) {
        if (line_ellipses.get(box)) |ellipses| {
            for (ellipses) |*line| {
                line.x = line.x.add(dx);
                line.y = line.y.add(dy);
                line.text_y = line.text_y.add(dy);
            }
        }
    }
    for (box.children.items) |child| shiftBox(child, line_ellipses, dx, dy);
}

/// Re-resolves the inherited pointer after an in-place style update. Anonymous
/// and text boxes have no declaration of their own; only a principal element
/// box keeps its computed `style.pointer`.
fn resolvePointers(box: *LayoutBox, inherited: style_mod.Pointer) void {
    box.pointer = if (box.kind == .element) box.style.pointer else inherited;
    for (box.children.items) |child| resolvePointers(child, box.pointer);
}

fn createElementBox(
    tree: *BoxTree,
    parent: *LayoutBox,
    node: *dom.Node,
    element: *dom.Element,
    computed: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
) !*LayoutBox {
    const allocator = tree.arena.allocator();
    const resolved = elementImage(node, element);
    const box = try allocator.create(LayoutBox);
    box.* = .{
        .kind = .element,
        .owner = node,
        .style = computed.*,
        .paint_delta = paint_delta,
        .pointer = computed.pointer,
        .parent = parent,
        .image = if (resolved) |value| value.image else null,
        .image_entry = if (resolved) |value| value.entry else null,
    };
    if (tree.cell_borders) {
        // Keep the requested border for paint, but take it out of the box model
        // so the border line sits on the box edge without reserving a cell.
        box.cell_border = style_mod.borderWidthsPtr(computed);
        box.style.border = .{};
    }
    try tree.mapBox(node, box);
    return box;
}

const ResolvedImage = struct {
    image: dom.Image,
    entry: ?*image_loader.Entry = null,
};

/// The replaced content an element renders, if any. Only `img` is replaced.
/// Explicit `setImage` payloads win; otherwise the document's image store
/// resolves the element's `src` key, and the runtime's cell size turns the
/// decoded pixel size into the intrinsic cell grid.
fn elementImage(node: *dom.Node, element: *const dom.Element) ?ResolvedImage {
    if (element.tag != .img) return null;
    if (node.imageContent()) |image| {
        return .{ .image = image };
    }
    const key = node.imageKey() orelse return null;
    const loaded = node.document.images.entryForKey(key) orelse return null;
    const cells = node.document.images.intrinsicCells(loaded) orelse return null;
    return .{
        .image = .{ .image_id = loaded.image_id, .width = cells.width, .height = cells.height },
        .entry = loaded,
    };
}

fn textBoxStyle(inherited: *const style_mod.ComputedStyle, flow: style_mod.TextFlow) style_mod.ComputedStyle {
    const resolved = style_mod.TextStyle.resolveFlow(style_mod.TextStyle.fromComputed(inherited.*), flow);
    return .{
        .white_space = resolved.white_space,
        .word_break = resolved.word_break,
        .overflow_wrap = resolved.overflow_wrap,
        .text_align = resolved.text_align,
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
    const allocator = tree.arena.allocator();
    const box = try allocator.create(LayoutBox);
    box.* = .{
        .kind = .text,
        .owner = node,
        .paint = text.paint,
        .paint_ref = text.paint_ref,
        .paint_delta = paint_delta,
        .style = textBoxStyle(inherited, text.flow),
        .pointer = inherited.pointer,
        .text = text.data,
        .parent = parent,
    };
    try tree.mapBox(node, box);
    return box;
}

fn parentIsFlex(parent: *const LayoutBox) bool {
    return parent.style.display == .flex or parent.style.display == .inline_flex;
}

/// Derive counters in tree order before flex ordering. Hidden items have
/// no box. Nested lists resolve independently when their children are built.
fn deriveListMarkers(tree: *BoxTree, parent: *LayoutBox) !void {
    const allocator = tree.arena.allocator();
    const owner = parent.owner;
    const ordered = owner != null and owner.?.asElementConst().tag == .ol;
    const reversed = ordered and owner.?.getAttribute("reversed") != null;
    var depth: usize = 0;
    var ancestor = parent.parent;
    while (ancestor) |outer| : (ancestor = outer.parent) {
        if (outer.owner) |node| switch (node.asElementConst().tag) {
            .ul, .ol => depth += 1,
            else => {},
        };
    }
    var count: usize = 0;
    if (reversed) {
        for (parent.children.items) |child| count += @intFromBool(child.style.display == .list_item);
    }
    const start = if (ordered) list.integer(owner.?.getAttribute("start")) else null;
    var counter = list.Counter.init(start, reversed, count);
    var gutter: usize = 0;
    for (parent.children.items) |child| {
        if (child.style.display != .list_item) continue;
        const item = child.owner.?;
        const ordinal = item.listOrdinal() orelse list.Ordinal{
            .number = if (ordered) counter.next(list.integer(item.getAttribute("value"))) else null,
            .depth = depth,
            .gutter = 0,
        };
        const label = try list.marker(allocator, ordinal.number, ordinal.depth);
        const width = item.document.measureText(label);
        try tree.list_markers.put(allocator, child, .{ .text = label, .width = Unit.fromUsize(width) });
        gutter = @max(gutter, width, ordinal.gutter);
    }
    for (parent.children.items) |child| {
        const marker = tree.list_markers.getPtr(child) orelse continue;
        const item_gutter = if (child.owner.?.listOrdinal()) |o| @max(o.gutter, marker.width.snap()) else gutter;
        marker.text = try list.alignMarker(allocator, marker.text, marker.width.snap(), item_gutter);
        marker.width = Unit.fromUsize(item_gutter);
        child.style.padding.left = child.style.padding.left.add(marker.width);
    }
}

fn collectChildren(
    tree: *BoxTree,
    parent: *LayoutBox,
    dom_parent: *dom.Node,
    run: *std.ArrayList(*LayoutBox),
    inherited: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
    flush_at_end: bool,
) std.mem.Allocator.Error!void {
    const allocator = tree.arena.allocator();
    const flex = parentIsFlex(parent);
    var has_list_items = false;
    // An inline element (`display: inline`) already participates in its
    // enclosing inline formatting context; its inline/text children do not
    // need an extra `anonymous_inline` wrapper.
    const inline_parent = parent.kind == .element and parent.style.display == .inline_;

    var child = dom_parent.first_child;
    while (child) |node| : (child = node.next) {
        if (node.hiddenByDisclosure()) continue;
        switch (node.kind) {
            .text => {
                const box = try createTextBox(tree, parent, node, node.asText(), inherited, paint_delta);
                if (inline_parent) {
                    try parent.children.append(allocator, box);
                } else {
                    try run.append(allocator, box);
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
                            try parent.children.append(allocator, box);
                            try populateBox(tree, box, node, element, &item_computed, paint_delta);
                        } else {
                            const box = try createElementBox(tree, parent, node, element, &computed, paint_delta);
                            try run.append(allocator, box);
                            try populateBox(tree, box, node, element, &computed, paint_delta);
                        }
                    },
                    .block, .list_item, .table, .table_row_group, .table_row, .table_cell, .flex => {
                        if (computed.display == .list_item) has_list_items = true;
                        try flushRun(tree, parent, run, inherited);
                        const box = try createElementBox(tree, parent, node, element, &computed, paint_delta);
                        try parent.children.append(allocator, box);
                        try populateBox(tree, box, node, element, &computed, paint_delta);
                    },
                }
            },
        }
    }

    if (flush_at_end) try flushRun(tree, parent, run, inherited);
    if (flush_at_end and (has_list_items or dom_parent.asElementConst().tag == .ul or dom_parent.asElementConst().tag == .ol))
        try deriveListMarkers(tree, parent);

    // CSS `order` reorders flex items for layout, painting and hit testing.
    // The sort is stable, so equal orders keep document order.
    if (flex and parent.children.items.len > 1) std.mem.sort(*LayoutBox, parent.children.items, {}, flexOrderLessThan);
    if (flush_at_end) try tree.updatePaintOrder(parent);
}

/// Creates the box children of one principal element box. An `img` is a void
/// replaced element: with a usable image it paints its content and has no box
/// children, and without one it holds a single synthesized text box for its
/// `alt` attribute (a browser renders the alt text of a broken image). Every
/// other element derives boxes from its DOM children.
fn populateBox(
    tree: *BoxTree,
    box: *LayoutBox,
    node: *dom.Node,
    element: *dom.Element,
    computed: *const style_mod.ComputedStyle,
    paint_delta: style_mod.PaintStyle,
) std.mem.Allocator.Error!void {
    if (element.tag == .img) {
        if (box.image != null) return;
        const alt = node.altText();
        if (alt.len > 0) try appendAltTextBox(tree, box, alt, computed, paint_delta);
        return;
    }
    if (element.tag == .br) {
        var newline = computed.*;
        newline.white_space = .pre_wrap;
        try appendAltTextBox(tree, box, "\n", &newline, paint_delta);
        return;
    }
    if (element.tag == .q and node.quoteEdges().start) try appendAltTextBox(tree, box, dom.open_quote, computed, paint_delta);
    var sub_run: std.ArrayList(*LayoutBox) = .empty;
    if (node.first_child != null) try collectChildren(tree, box, node, &sub_run, computed, paint_delta, true);
    if (element.tag == .q and node.quoteEdges().end) try appendAltTextBox(tree, box, dom.close_quote, computed, paint_delta);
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
    const allocator = tree.arena.allocator();
    const box = try allocator.create(LayoutBox);
    box.* = .{
        .kind = .text,
        .paint_delta = paint_delta,
        .style = textBoxStyle(inherited, .{}),
        .pointer = inherited.pointer,
        .text = text,
        .parent = parent,
    };
    try parent.children.append(allocator, box);
}

fn flexOrderLessThan(_: void, a: *LayoutBox, b: *LayoutBox) bool {
    return a.style.order < b.style.order;
}

fn flushRun(
    tree: *BoxTree,
    parent: *LayoutBox,
    run: *std.ArrayList(*LayoutBox),
    style_base: *const style_mod.ComputedStyle,
) !void {
    if (run.items.len == 0) return;
    const allocator = tree.arena.allocator();
    const flex = parentIsFlex(parent);

    var style = style_base.*;
    style.position = .static;
    style.top = .auto;
    style.right = .auto;
    style.bottom = .auto;
    style.left = .auto;
    style.width = .auto;
    style.height = .auto;
    style.min_width = .auto;
    style.max_width = .auto;
    style.background = null;
    style.background_pattern = .none;
    style.overflow = .visible;
    style.text_overflow = .clip;
    style.z_index = 0;
    style.margin = .{};
    style.padding = .{};
    style.border = .{};
    style.border_style = .none;
    style.border_color = null;
    style.translate_x = Unit.zero;
    style.translate_y = Unit.zero;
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
    style.flex_basis = .auto;
    style.order = 0;
    style.gap = .{};

    const box = try allocator.create(LayoutBox);
    box.* = .{
        .kind = if (flex) .anonymous_flex_item else .anonymous_inline,
        .style = style,
        .pointer = parent.pointer,
        .parent = parent,
    };
    if (flex) {
        // A flex item is a block container. Its bare text run is one inline
        // formatting context, so wrap the run in an anonymous inline box the
        // same way a block container does; the block layout then lays the run
        // out as one line instead of one line per text node. Intrinsic width
        // follows from the anonymous inline box's summed run.
        const inline_box = try allocator.create(LayoutBox);
        var inline_style = style;
        inline_style.display = .inline_;
        inline_box.* = .{
            .kind = .anonymous_inline,
            .style = inline_style,
            .pointer = parent.pointer,
            .parent = box,
        };
        try inline_box.children.appendSlice(allocator, run.items);
        for (inline_box.children.items) |child| child.parent = inline_box;
        try box.children.append(allocator, inline_box);
    } else {
        try box.children.appendSlice(allocator, run.items);
        for (box.children.items) |child| child.parent = box;
    }
    try parent.children.append(allocator, box);
    run.clearRetainingCapacity();
}

fn onReset(context: *anyopaque) void {
    const tree: *BoxTree = @ptrCast(@alignCast(context));
    tree.releaseNodeMappings();
    tree.markFullRebuild();
}

fn onMutation(context: *anyopaque, _: *dom.Node, kind: dom.MutationKind) void {
    const tree: *BoxTree = @ptrCast(@alignCast(context));
    if (!tree.auto_invalidate) return;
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
