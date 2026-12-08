//! A document, a viewport, and the double-buffered cell renderer.

const std = @import("std");
const screen = @import("terminal/screen.zig");
const ansi = @import("terminal/ansi.zig");
const cell = @import("render/cell.zig");
const cell_border = @import("render/cell_border.zig");
const dom = @import("dom/dom.zig");
const box = @import("layout/box.zig");
const frame_mod = @import("render/frame.zig");
const layout = @import("layout/layout.zig");
const image_mod = @import("terminal/image.zig");
const paint = @import("render/paint.zig");
const pointer_mod = @import("terminal/pointer.zig");
const style = @import("style/style.zig");

pub const ColorDepth = cell.ColorDepth;
pub const Pointer = style.Pointer;

fn invalidateLoadedImages(context: *anyopaque) void {
    const tree: *box.BoxTree = @ptrCast(@alignCast(context));
    tree.markFullRebuild();
}

pub const Options = struct {
    cols: usize,
    rows: usize,
    tab_size: usize = 4,
    color_depth: ColorDepth = .rgb,
    measure_width: *const fn (u21) u2 = dom.defaultMeasureWidth,
    /// The terminal implements the cell-border protocol. Hosts set this after
    /// probing the terminal; when false, borders keep their box-drawing
    /// fallback and reserve layout cells.
    cell_borders: bool = false,
    /// Emit the kitty OSC 22 pointer shape when `pointer` changes. Off by
    /// default because the pointer is terminal-global output, not part of the
    /// grid; hosts that already track the mouse (the TUI) opt in.
    pointer_shapes: bool = false,
    /// Kitty runtime used to upload images loaded with `Node.setSrc`. The host
    /// keeps flushing it before frames, as it does for other terminal images.
    image_runtime: ?*image_mod.Runtime = null,
    /// Base path for relative `src` values. The Markdown preview sets the
    /// source document's folder here.
    image_base_path: []const u8 = "",
};

pub const RenderOptions = struct {
    synchronized: bool = true,
};

/// A host overlay painted after the tree and before ANSI encoding. Native
/// overlays such as `ContextMenu` use this hook so their cells take part in
/// the normal frame diff and clipping.
pub const Overlay = struct {
    context: ?*anyopaque = null,
    paint: *const fn (context: ?*anyopaque, grid: *cell.CellGrid) void,
};

pub const Surface = struct {
    allocator: std.mem.Allocator,
    doc: dom.Document,
    box_tree: *box.BoxTree,
    frame: frame_mod.Frame,
    color_depth: ColorDepth,
    /// The negotiated paint extensions. The box tree separately controls
    /// whether ordinary borders take up layout cells.
    border_capabilities: cell_border.Capabilities = .{},
    pointer_shapes: bool = false,
    /// Desired pointer shape for the next rendered frame. The host updates it
    /// from mouse events; the renderer diffs it against `pointer_state`.
    pointer: Pointer = .default,
    pointer_state: pointer_mod.State = .{},
    first_frame: bool = true,
    presented_text_cursor: ?screen.TextCursor = null,
    /// The last pointer cell reported through `updateHoverAt`. Kept so a
    /// cleared or rebuilt tree can re-resolve its hover target on the next
    /// paint without the host re-sending the pointer position.
    hover_cell: ?[2]usize = null,
    pressed_control: ?ControlId = null,
    /// Retained ANSI scratch buffer reused across `renderWithOverlay` calls so
    /// steady-state frames do not allocate/free an output slice every render.
    ansi_buf: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Surface {
        var doc = try dom.Document.init(allocator, .{
            .cols = options.cols,
            .rows = options.rows,
            .tab_size = options.tab_size,
            .measure_width = options.measure_width,
            .image_runtime = options.image_runtime,
            .image_base_path = options.image_base_path,
        });
        errdefer doc.deinit();

        var frame = try frame_mod.Frame.init(allocator, doc.cols, doc.rows);
        errdefer frame.deinit();

        const box_tree = try box.BoxTree.create(allocator);
        errdefer box_tree.destroy();
        box_tree.cell_borders = options.cell_borders;
        doc.setObserver(box_tree.observer());
        errdefer doc.setObserver(null);
        doc.setGeometryProvider(box_tree.geometryProvider());
        errdefer doc.setGeometryProvider(null);
        doc.images.setLayoutInvalidator(.{ .context = box_tree, .notify = invalidateLoadedImages });

        return .{
            .allocator = allocator,
            .doc = doc,
            .box_tree = box_tree,
            .frame = frame,
            .color_depth = options.color_depth,
            .pointer_shapes = options.pointer_shapes,
        };
    }

    pub fn deinit(self: *Surface) void {
        self.setPressedControl(null);
        self.ansi_buf.deinit(self.allocator);
        self.doc.images.setLayoutInvalidator(null);
        self.doc.setObserver(null);
        self.doc.setGeometryProvider(null);
        self.doc.deinit();
        self.box_tree.destroy();
        self.frame.deinit();
    }

    /// Attaches or replaces the kitty runtime used by `Node.setSrc` images.
    /// Previously loaded sources are re-uploaded on their next paint.
    pub fn setImageRuntime(self: *Surface, runtime: ?*image_mod.Runtime) void {
        if (self.doc.images.runtime == runtime) return;
        self.doc.setImageRuntime(runtime);
        self.box_tree.markFullRebuild();
    }

    /// Sets the base path used to resolve relative image sources.
    pub fn setImageBasePath(self: *Surface, base_path: []const u8) !void {
        try self.doc.setImageBasePath(base_path);
        self.box_tree.markFullRebuild();
    }

    pub fn document(self: *Surface) *dom.Document {
        return &self.doc;
    }

    /// Switches between cell borders and the box-drawing fallback. The box tree
    /// is rebuilt because border widths take part in layout only in fallback
    /// mode; the first render after a change repaints affected rows.
    pub fn setCellBorders(self: *Surface, enabled: bool) void {
        if (self.box_tree.cell_borders == enabled) return;
        self.box_tree.cell_borders = enabled;
        self.box_tree.needs_rebuild = true;
        self.box_tree.needs_layout = true;
    }

    pub fn cellBorders(self: *const Surface) bool {
        return self.box_tree.cell_borders;
    }

    /// Enables or disables OSC 22 emission. Disabling does not emit a reset;
    /// the host owns that transition through `pointer_state`.
    pub fn setPointerShapes(self: *Surface, enabled: bool) void {
        self.pointer_shapes = enabled;
    }

    pub fn pointerShapes(self: *const Surface) bool {
        return self.pointer_shapes;
    }

    /// Records the pointer shape the next render should show. Returns true when
    /// the shape changed, so a host can schedule a redraw.
    pub fn setPointer(self: *Surface, shape: Pointer) bool {
        if (self.pointer == shape) return false;
        self.pointer = shape;
        return true;
    }

    pub fn grid(self: *Surface) *const cell.CellGrid {
        return self.frame.present();
    }

    /// Writable view of the grid the last `paintFrame` produced. Terminal
    /// graphics overlays (image placeholders) write here before the caller
    /// composites the grid; the writes are part of the following frame diff.
    pub fn presentedGrid(self: *Surface) *cell.CellGrid {
        return self.frame.presentMut();
    }

    /// Reallocates the double buffers for a new terminal viewport and marks the
    /// box tree dirty. The caller owns the document and should rebuild (or
    /// adjust) its tree afterwards; the next layout pass resolves percentages
    /// and absolute geometry against the new size. The following frame clears
    /// the terminal because a resize may have reflowed the old contents.
    pub fn resize(self: *Surface, cols: usize, rows: usize) !void {
        const new_cols = @max(cols, 1);
        const new_rows = @max(rows, 1);
        if (new_cols == self.doc.cols and new_rows == self.doc.rows) return;

        var frame = try frame_mod.Frame.init(self.allocator, new_cols, new_rows);
        errdefer frame.deinit();
        self.frame.deinit();
        self.frame = frame;
        self.doc.cols = new_cols;
        self.doc.rows = new_rows;
        self.box_tree.needs_rebuild = true;
        self.box_tree.needs_layout = true;
        self.first_frame = true;
        if (self.hover_cell) |point| {
            if (point[0] >= new_cols or point[1] >= new_rows) {
                self.hover_cell = null;
                _ = self.doc.clearHover();
            }
        }
    }

    /// Lays out the current tree and paints it into the next frame without
    /// encoding ANSI. Hosts that composite several surfaces use this and read
    /// `grid()` afterwards; `render` is the one-surface convenience.
    pub fn paintFrame(self: *Surface) !void {
        try self.ensureLayout();
        self.resolveHover();
        self.frame.begin();
        try paint.paintTreeWithBorderCapabilities(self.box_tree, &self.doc, &self.frame.next, self.border_capabilities);
        self.frame.swap();
    }

    /// Paints this viewport into a host frame with the same dimensions.
    pub fn paintInto(self: *Surface, target: *cell.CellGrid) !void {
        std.debug.assert(target.cols == self.doc.cols and target.rows == self.doc.rows);
        try self.ensureLayout();
        self.resolveHover();
        try paint.paintTreeWithBorderCapabilities(self.box_tree, &self.doc, target, self.border_capabilities);
    }

    /// Lays out the current tree, paints it, diffs it against the previous
    /// frame and writes the ANSI delta. An unchanged frame writes nothing.
    pub fn render(self: *Surface, writer: *std.Io.Writer, options: RenderOptions) !void {
        return self.renderWithOverlay(writer, options, null);
    }

    /// Like `render`, but lets a host paint a native overlay into the frame
    /// after the tree and before the ANSI diff. The overlay participates in
    /// the same double-buffered frame, so the next frame clears its cells.
    pub fn renderWithOverlay(
        self: *Surface,
        writer: *std.Io.Writer,
        options: RenderOptions,
        overlay: ?Overlay,
    ) !void {
        if (self.first_frame) {
            try writer.writeAll("\x1b[2J\x1b[H");
            self.first_frame = false;
        }

        if (self.pointer_shapes) try self.pointer_state.update(writer, self.pointer);

        try self.ensureLayout();
        self.resolveHover();
        self.frame.begin();
        try paint.paintTreeWithBorderCapabilities(self.box_tree, &self.doc, &self.frame.next, self.border_capabilities);
        if (overlay) |value| value.paint(value.context, &self.frame.next);

        try ansi.encodeInto(
            self.allocator,
            &self.ansi_buf,
            if (self.frame.have_prev) &self.frame.prev else null,
            &self.frame.next,
            .{
                .color_depth = self.color_depth,
                .synchronized = options.synchronized,
            },
        );
        if (self.ansi_buf.items.len != 0) try writer.writeAll(self.ansi_buf.items);

        const cursor = self.frame.next.text_cursor;
        if (cursor) |position| {
            // Painting a changed row also moves the terminal's hardware cursor.
            if (self.ansi_buf.items.len != 0 or !std.meta.eql(cursor, self.presented_text_cursor))
                try position.show(writer);
        } else if (self.presented_text_cursor != null) {
            try screen.hideCursor(writer);
        }
        self.presented_text_cursor = cursor;
        self.frame.swap();
    }

    /// The element under a viewport cell, or null when nothing was hit. The
    /// box tree is rebuilt and solved first when mutations are pending, so a
    /// pointer can be resolved before the next frame is painted. A cell's
    /// center is the point tested.
    pub fn elementFromPoint(self: *Surface, col: usize, row: usize) !?*dom.Node {
        try self.ensureLayout();
        const x = style.LayoutUnit.fromUsize(col).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(row).add(style.LayoutUnit.half);
        return self.box_tree.elementFromPoint(x, y);
    }

    /// Routes a viewport mouse event through the hit element's DOM listeners.
    /// Returns whether hover changed, so a host can repaint after idle motion.
    pub fn dispatchMouseAt(self: *Surface, event: *dom.MouseEvent) !bool {
        const moving = event.kind == .move;
        const changed = moving and try self.updateHoverAt(event.x, event.y);
        const target = (if (moving) self.doc.hoverTarget() else try self.elementFromPoint(event.x, event.y)) orelse {
            self.setPressedControl(null);
            return changed;
        };
        const control = activationControl(target);
        // Registered pane bodies can rebuild the DOM between a press and a
        // release. An explicit element ID keeps the same control identifiable.
        const control_id: ?ControlId = if (control) |node| controlId(node) else null;
        const pressed = self.pressed_control;
        // Mouseup can replace the control and rebuild layout before click.
        // Keep its pointer identity reserved throughout that comparison.
        if (event.kind == .up) {
            if (self.controlNode(pressed)) |node| _ = node.retain();
        }
        defer if (event.kind == .up) {
            if (self.controlNode(pressed)) |node| node.release();
        };
        if (event.kind == .down) self.setPressedControl(if (event.button == .left) control_id else null);
        if (event.kind == .up or (moving and !std.meta.eql(control_id, pressed))) self.setPressedControl(null);
        self.doc.dispatchMouse(target, event);
        if (control != null and event.button == .left) {
            if (event.kind == .up and std.meta.eql(pressed, control_id)) {
                var click = dom.MouseEvent{ .kind = .click, .button = .left, .x = event.x, .y = event.y, .mods = event.mods };
                // A mouseup listener may have removed or replaced the control.
                if (try self.elementFromPoint(event.x, event.y)) |hit| {
                    if (activationControl(hit)) |current| {
                        if (std.meta.eql(controlId(current), pressed.?)) self.doc.dispatchMouse(current, &click);
                    }
                }
            }
            if (event.kind == .down or event.kind == .up) event.stopPropagation();
        }
        return changed;
    }

    fn activationControl(target: *dom.Node) ?*dom.Node {
        var current: ?*dom.Node = target;
        while (current) |node| : (current = node.parent) {
            if (node.isElement() and (node.asElement().tag == .button or node.isCheckbox())) return node;
        }
        return null;
    }

    const ControlId = union(enum) { id_hash: u64, node: struct { address: *dom.Node, generation: u64 } };

    fn controlNode(self: *Surface, id: ?ControlId) ?*dom.Node {
        const control = id orelse return null;
        return if (control == .node and control.node.generation == self.doc.generation) control.node.address else null;
    }

    fn setPressedControl(self: *Surface, id: ?ControlId) void {
        if (self.controlNode(id)) |node| _ = node.retain();
        if (self.controlNode(self.pressed_control)) |old| old.release();
        self.pressed_control = id;
    }

    fn controlId(node: *dom.Node) ControlId {
        if (node.getAttribute("id")) |id| return .{ .id_hash = std.hash.Wyhash.hash(0, id) };
        return .{ .node = .{ .address = node, .generation = node.document.generation } };
    }

    /// The computed mouse pointer shape under a viewport cell, or null when no
    /// box contains it. Style inheritance and hit-test clipping follow
    /// `elementFromPoint`; text nodes report the container's shape.
    pub fn pointerAt(self: *Surface, col: usize, row: usize) !?Pointer {
        try self.ensureLayout();
        const x = style.LayoutUnit.fromUsize(col).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(row).add(style.LayoutUnit.half);
        return self.box_tree.pointerAt(x, y);
    }

    /// Moves the pointer to a viewport cell and remembers it, so the hover
    /// target can be re-resolved after the tree is rebuilt. Returns whether the
    /// hover target changed. Hover is paint state only and never dirties
    /// layout. A point outside the viewport clears the hover.
    pub fn updateHoverAt(self: *Surface, col: usize, row: usize) !bool {
        try self.ensureLayout();
        if (col >= self.doc.cols or row >= self.doc.rows) {
            self.hover_cell = null;
            return self.doc.clearHover();
        }
        self.hover_cell = .{ col, row };
        const x = style.LayoutUnit.fromUsize(col).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(row).add(style.LayoutUnit.half);
        return self.doc.setHoverTarget(self.box_tree.elementFromPoint(x, y));
    }

    /// Clears the stored pointer and the hover target, for a pointer that left
    /// the surface. Returns whether the target changed.
    pub fn clearHover(self: *Surface) bool {
        self.hover_cell = null;
        return self.doc.clearHover();
    }

    /// Re-resolves the stored pointer cell after the document was cleared or
    /// rebuilt under a stationary pointer. No-op without a stored cell or when
    /// the current target is still valid.
    fn resolveHover(self: *Surface) void {
        const point = self.hover_cell orelse return;
        if (self.doc.hover_target != null) return;
        if (point[0] >= self.doc.cols or point[1] >= self.doc.rows) {
            _ = self.doc.clearHover();
            return;
        }
        const x = style.LayoutUnit.fromUsize(point[0]).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(point[1]).add(style.LayoutUnit.half);
        _ = self.doc.setHoverTarget(self.box_tree.elementFromPoint(x, y));
    }

    pub fn ensureLayout(self: *Surface) !void {
        if (self.box_tree.needs_rebuild) {
            try self.box_tree.rebuild(&self.doc);
        }
        if (self.box_tree.needs_layout) {
            try layout.layoutTree(self.box_tree, &self.doc);
        }
        self.doc.text_selection.refreshPaint();
    }
};
