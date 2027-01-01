//! A document, a viewport, and the double-buffered cell renderer.
//! The terminal has one mouse pointer. Blur or resize can interrupt a drag
//! without reporting a release. Use pointercancel and the last hover cell
//! when there is no position report. There are no touch IDs or pressure.
//! Native modal layers have no element tree, so the viewport root stands
//! in for the backdrop after pointer capture and before normal hit testing.
//! TermDOM runs frame callbacks before rendering. Mounted terminal parts
//! have persistent callbacks with WebKit-style cancellation during delivery.

const std = @import("std");
const screen = @import("terminal/screen.zig");
const ansi = @import("terminal/ansi.zig");
const cell = @import("render/cell.zig");
const cell_border = @import("render/cell_border.zig");
const display_list = @import("render/display_list.zig");
const dom = @import("dom/dom.zig");
const dispatchWindowMouse = @import("dom/event.zig").dispatchWindowMouse;
const box = @import("layout/box.zig");
const frame_mod = @import("render/frame.zig");
const layout = @import("layout/layout.zig");
const image_mod = @import("terminal/image.zig");
const paint = @import("render/paint.zig");
const pointer_mod = @import("terminal/pointer.zig");
const spinner_mod = @import("spinner.zig");
const style = @import("style/style.zig");

pub const ColorDepth = cell.ColorDepth;
pub const Pointer = style.Pointer;

fn invalidateLoadedImages(context: *anyopaque) void {
    const tree: *box.BoxTree = @ptrCast(@alignCast(context));
    tree.markFullRebuild();
}

fn requestAnimationFrame(context: *anyopaque) void {
    const window: *Window = @ptrCast(@alignCast(context));
    window.requestPresentation();
}

pub const Options = struct {
    cols: usize,
    rows: usize,
    tab_size: usize = 4,
    color_depth: ColorDepth = .rgb,
    measure_width: *const fn (u21) u2 = dom.defaultMeasureWidth,
    /// Enable the built-in `Node.setTestId` attribute and test-id queries.
    test_ids: bool = false,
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

pub const GuiOptions = struct {
    viewport: style.ViewportMetrics = style.ViewportMetrics.gui(960, 640, 1.0, 8.0, 16.0),
    tab_size: usize = 4,
    test_ids: bool = false,
    image_base_path: []const u8 = "",
    default_foreground: style.Color = .{ .r = 226, .g = 226, .b = 238 },
};

pub const RenderOptions = struct {
    synchronized: bool = true,
};

/// A 0-based, half-open rectangle in terminal cells.
pub const CellRect = struct {
    x: usize,
    y: usize,
    right: usize,
    bottom: usize,
};

pub const TestIdRect = struct {
    test_id: []const u8,
    rect: CellRect,
};

/// A host overlay painted after the tree and before ANSI encoding. Native
/// overlays such as `ContextMenu` use this hook so their cells take part in
/// the normal frame diff and clipping.
pub const Overlay = struct {
    context: ?*anyopaque = null,
    paint: *const fn (context: ?*anyopaque, grid: *cell.CellGrid) void,
};

/// Backing storage used for presentation. Only the window creates or resizes it.
const TuiSurface = struct {
    frame: frame_mod.Frame,
    ansi_buf: std.ArrayList(u8) = .empty,
    presented_text_cursor: ?screen.TextCursor = null,
};

const GuiSurface = struct {
    display_list: display_list.DisplayList,
};

const Surface = union(enum) {
    tui: TuiSurface,
    gui: GuiSurface,
};

pub const Window = struct {
    /// Outcome of a registered window cursor provider.
    pub const CursorResult = union(enum) {
        /// Defer to lower-priority providers or the focused DOM text input.
        pass,
        /// Hide the hardware caret (for example while a modal overlay owns focus).
        suppress,
        /// Show the hardware caret at this viewport position and style.
        caret: screen.TextCursor,
    };

    /// An owner-registered caret provider queried after layout and paint.
    /// Built-in DOM `textCursor()` resolves at priority 0: providers with
    /// `priority > 0` can override or suppress the DOM caret, while providers
    /// with `priority <= 0` supply fallbacks when no DOM text input owns focus.
    pub const CursorProvider = struct {
        context: *anyopaque,
        resolve: *const fn (context: *anyopaque) CursorResult,
        priority: i32 = 0,
    };

    pub const CursorRegistration = struct {
        id: u64,
    };

    const RegisteredCursorProvider = struct {
        id: u64,
        provider: CursorProvider,
    };

    allocator: std.mem.Allocator,
    doc: dom.Document,
    box_tree: *box.BoxTree,
    backing: Surface,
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
    /// The last pointer position in logical layout units reported through
    /// `updateHoverAt` / `updateHoverAtLogical`. Kept so a cleared or rebuilt
    /// tree can re-resolve its hover target on the next paint without the host
    /// re-sending the pointer position.
    hover_point: ?[2]style.LayoutUnit = null,
    pressed_control: ?ControlId = null,
    /// Native presentation scheduler registered by the host. A viewer calls
    /// `requestPresentation` after changing model/view state; the host
    /// coalesces the request into one presentation for the next turn.
    presentation_scheduler: ?PresentationScheduler = null,
    /// One host presentation request is outstanding for pending document work.
    /// A presentation flush clears it before painting so work queued during
    /// the paint schedules the following frame.
    presentation_pending: bool = false,
    /// Workbench preparation updates retained DOM nodes for the frame about to
    /// paint; those mutations must not request a second presentation.
    preparing_presentation: bool = false,
    /// Host wake mechanism for spinner animations. The window owns the single
    /// active animation deadline; the host only supplies one-shot scheduling.
    animation_scheduler: ?AnimationScheduler = null,
    animation_armed: bool = false,
    cursor_providers: std.ArrayList(RegisteredCursorProvider) = .empty,
    next_cursor_provider_id: u64 = 1,

    pub const PresentationScheduler = struct {
        context: *anyopaque,
        request: *const fn (*anyopaque) void,
    };

    pub const AnimationScheduler = struct {
        context: *anyopaque,
        /// Arms or replaces a single wake at `delay_ms`, or cancels it with
        /// `null`. The host calls `Window.tickAnimations()` when it fires.
        schedule: *const fn (*anyopaque, ?u64) void,
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) !Window {
        var doc = try dom.Document.init(allocator, .{
            .cols = options.cols,
            .rows = options.rows,
            .tab_size = options.tab_size,
            .measure_width = options.measure_width,
            .test_ids = options.test_ids,
            .image_runtime = options.image_runtime,
            .image_base_path = options.image_base_path,
        });
        errdefer doc.deinit();
        doc.window_document = true;

        var buffers = try frame_mod.Frame.init(allocator, doc.cols, doc.rows);
        errdefer buffers.deinit();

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
            .backing = .{ .tui = .{ .frame = buffers } },
            .color_depth = options.color_depth,
            .pointer_shapes = options.pointer_shapes,
        };
    }

    /// Initializes a GUI-mode window backed by a `DisplayList` instead of a
    /// terminal `CellGrid` double buffer.
    pub fn initGui(allocator: std.mem.Allocator, options: GuiOptions) !Window {
        var doc = try dom.Document.init(allocator, .{
            .viewport = options.viewport,
            .tab_size = options.tab_size,
            .test_ids = options.test_ids,
            .image_base_path = options.image_base_path,
        });
        errdefer doc.deinit();
        doc.window_document = true;

        const box_tree = try box.BoxTree.create(allocator);
        errdefer box_tree.destroy();
        doc.setObserver(box_tree.observer());
        errdefer doc.setObserver(null);
        doc.setGeometryProvider(box_tree.geometryProvider());
        errdefer doc.setGeometryProvider(null);
        doc.images.setLayoutInvalidator(.{ .context = box_tree, .notify = invalidateLoadedImages });

        var list = display_list.DisplayList.init(allocator);
        list.default_foreground = options.default_foreground;

        return .{
            .allocator = allocator,
            .doc = doc,
            .box_tree = box_tree,
            .backing = .{ .gui = .{ .display_list = list } },
            .color_depth = .rgb,
            .pointer_shapes = false,
        };
    }

    pub fn backendMode(self: *const Window) style.BackendMode {
        return switch (self.backing) {
            .tui => .tui,
            .gui => .gui,
        };
    }

    pub fn deinit(self: *Window) void {
        self.doc.setSpinnerObserver(null);
        if (self.animation_armed) {
            if (self.animation_scheduler) |scheduler| scheduler.schedule(scheduler.context, null);
        }
        self.animation_armed = false;
        self.animation_scheduler = null;
        self.doc.owner_window = null;
        self.presentation_scheduler = null;
        self.presentation_pending = false;
        self.cursor_providers.deinit(self.allocator);
        self.setPressedControl(null);
        switch (self.backing) {
            .tui => |*tui| tui.ansi_buf.deinit(self.allocator),
            .gui => |*gui| gui.display_list.deinit(),
        }
        self.doc.images.setLayoutInvalidator(null);
        self.doc.setObserver(null);
        self.doc.setGeometryProvider(null);
        self.doc.deinit();
        self.box_tree.destroy();
        switch (self.backing) {
            .tui => |*tui| tui.frame.deinit(),
            .gui => {},
        }
    }

    /// Attaches or replaces the kitty runtime used by `Node.setSrc` images.
    /// Previously loaded sources are re-uploaded on their next paint.
    pub fn setImageRuntime(self: *Window, runtime: ?*image_mod.Runtime) void {
        if (self.doc.images.imageRuntime() == runtime) return;
        self.doc.setImageRuntime(runtime);
        self.box_tree.markFullRebuild();
    }

    pub fn imageRuntime(self: *const Window) ?*image_mod.Runtime {
        return self.doc.imageRuntime();
    }

    /// Sets the base path used to resolve relative image sources.
    pub fn setImageBasePath(self: *Window, base_path: []const u8) !void {
        try self.doc.setImageBasePath(base_path);
        self.box_tree.markFullRebuild();
    }

    pub fn document(self: *Window) *dom.Document {
        self.doc.owner_window = self;
        self.doc.images.setOnAnimationFrame(.{ .context = self, .notify = requestAnimationFrame });
        self.doc.setSpinnerObserver(.{ .context = self, .changed = onSpinnerChanged });
        return &self.doc;
    }

    fn onSpinnerChanged(context: *anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(context));
        self.syncAnimationTimer();
        self.requestPresentation();
    }

    fn syncAnimationTimer(self: *Window) void {
        const active = self.doc.hasActiveSpinnerAnimations();
        if (active) {
            if (!self.animation_armed) {
                if (self.animation_scheduler) |scheduler| {
                    scheduler.schedule(scheduler.context, spinner_mod.frame_interval_ms);
                    self.animation_armed = true;
                }
            }
        } else if (self.animation_armed) {
            self.animation_armed = false;
            if (self.animation_scheduler) |scheduler| scheduler.schedule(scheduler.context, null);
        }
    }

    pub fn setAnimationScheduler(self: *Window, scheduler: ?AnimationScheduler) void {
        if (self.animation_armed) {
            if (self.animation_scheduler) |previous| previous.schedule(previous.context, null);
            self.animation_armed = false;
        }
        self.animation_scheduler = scheduler;
        if (scheduler != null) self.syncAnimationTimer();
    }

    /// Called by the host after the animation wake fires (or directly by tests
    /// without a scheduler). Advances every connected spinner one frame,
    /// reschedules the next wake when needed and requests a presentation.
    pub fn tickAnimations(self: *Window) void {
        self.animation_armed = false;
        _ = self.doc.advanceSpinnerAnimations();
        self.syncAnimationTimer();
        self.requestPresentation();
    }

    /// The window that owns `document`, when it was exposed by a `Window`.
    pub fn windowOf(doc: *dom.Document) ?*Window {
        const owner = doc.owner_window orelse return null;
        return @ptrCast(@alignCast(owner));
    }

    pub fn addEventListener(self: *Window, listener: @import("dom/event.zig").Listener) !void {
        try self.doc.addWindowEventListener(listener);
    }

    pub fn removeEventListener(self: *Window, listener: @import("dom/event.zig").Listener) bool {
        return self.doc.removeWindowEventListener(listener);
    }

    pub fn activeElement(self: *const Window) ?*dom.Node {
        return self.doc.activeElement();
    }

    pub fn focus(self: *Window, node: *dom.Node) bool {
        return self.doc.focus(node);
    }

    pub fn blur(self: *Window) void {
        self.doc.blur();
    }

    /// Switches between cell borders and the box-drawing fallback. The box tree
    /// is rebuilt because border widths take part in layout only in fallback
    /// mode; the first render after a change repaints affected rows.
    pub fn setCellBorders(self: *Window, enabled: bool) void {
        if (self.box_tree.cell_borders == enabled) return;
        self.box_tree.cell_borders = enabled;
        self.box_tree.needs_rebuild = true;
        self.box_tree.needs_layout = true;
    }

    pub fn cellBorders(self: *const Window) bool {
        return self.box_tree.cell_borders;
    }

    /// Enables or disables OSC 22 emission. Disabling does not emit a reset;
    /// the host owns that transition through `pointer_state`.
    pub fn setPointerShapes(self: *Window, enabled: bool) void {
        self.pointer_shapes = enabled;
    }

    pub fn resetPointer(self: *Window, writer: *std.Io.Writer) !void {
        try self.pointer_state.reset(writer);
    }

    pub fn setPresentationScheduler(self: *Window, scheduler: ?PresentationScheduler) void {
        self.presentation_scheduler = scheduler;
        if (scheduler == null) self.presentation_pending = false;
    }

    pub fn requestPresentation(self: *Window) void {
        if (self.presentation_pending) return;
        const scheduler = self.presentation_scheduler orelse return;
        self.presentation_pending = true;
        scheduler.request(scheduler.context);
    }

    pub fn beginPresentationPreparation(self: *Window) void {
        self.preparing_presentation = true;
    }

    pub fn endPresentationPreparation(self: *Window) void {
        self.preparing_presentation = false;
    }

    pub fn requestPresentationForMutation(self: *Window) void {
        if (self.preparing_presentation) return;
        self.requestPresentation();
    }

    /// Marks the queued presentation as consumed before a frame paints.
    fn beginPresentation(self: *Window) void {
        self.presentation_pending = false;
    }

    pub fn invalidate(self: *Window) void {
        switch (self.backing) {
            .tui => |*tui| tui.frame.invalidate(),
            .gui => self.requestPresentation(),
        }
    }

    pub const ManualLayoutBatch = struct {
        previous_auto_invalidate: bool,
        had_pending_rebuild: bool,
    };

    pub const SubtreeSyncOutcome = enum {
        added,
        rebuilt,
        translated,
        needs_full_rebuild,
    };

    /// Marks the window's layout tree for a full rebuild on the next layout pass.
    pub fn markFullRebuild(self: *Window) void {
        self.box_tree.markFullRebuild();
    }

    /// Suspends automatic per-mutation invalidation during a virtualized view's
    /// manual subtree sync, returning prior state for `endManualLayoutBatch`.
    pub fn beginManualLayoutBatch(self: *Window) ManualLayoutBatch {
        const state = ManualLayoutBatch{
            .previous_auto_invalidate = self.box_tree.auto_invalidate,
            .had_pending_rebuild = self.box_tree.needs_rebuild,
        };
        self.box_tree.setAutoInvalidate(false);
        return state;
    }

    pub fn endManualLayoutBatch(self: *Window, state: ManualLayoutBatch) void {
        self.box_tree.setAutoInvalidate(state.previous_auto_invalidate);
    }

    /// Performs a full box rebuild + layout and disables auto-invalidation for
    /// standalone virtualized views that incrementally sync line subtrees.
    pub fn rebuildAndLayoutManual(self: *Window) !void {
        try self.box_tree.rebuild(&self.doc);
        try layout.layoutTree(self.box_tree, &self.doc);
        self.box_tree.setAutoInvalidate(false);
    }

    /// Incrementally adds, rebuilds, or vertically translates a single element
    /// subtree inside a manual layout batch.
    pub fn syncElementSubtree(self: *Window, node: *dom.Node, expected_y: f64, children_dirty: bool) !SubtreeSyncOutcome {
        const existing = self.box_tree.find(node);
        if (existing == null) {
            const added = (try self.box_tree.addSubtree(node)) orelse return .needs_full_rebuild;
            try layout.layoutSubtree(self.box_tree, &self.doc, added);
            return .added;
        }
        if (children_dirty) {
            const rebuilt = (try self.box_tree.rebuildSubtree(node)) orelse return .needs_full_rebuild;
            try layout.layoutSubtree(self.box_tree, &self.doc, rebuilt);
            return .rebuilt;
        }
        const dy = expected_y - existing.?.rect.floatY();
        _ = self.box_tree.translateSubtree(node, style.LayoutUnit.zero, style.LayoutUnit.fromFloat(dy));
        return .translated;
    }

    /// Removes a disposed element's layout subtree during incremental sync.
    pub fn removeLayoutSubtree(self: *Window, node: *dom.Node) void {
        self.box_tree.removeSubtree(node);
    }

    /// Builds and lays out a newly attached DOM node's subtree. Returns false
    /// when a parent box is missing and a full rebuild is required.
    pub fn addLayoutSubtree(self: *Window, node: *dom.Node) !bool {
        const added = (try self.box_tree.addSubtree(node)) orelse return false;
        try layout.layoutSubtree(self.box_tree, &self.doc, added);
        return true;
    }

    /// Rebuilds and lays out a retained node's subtree from its current DOM.
    /// Returns false when the node has no layout box and a full rebuild is needed.
    pub fn rebuildLayoutSubtree(self: *Window, node: *dom.Node) !bool {
        const rebuilt = (try self.box_tree.rebuildSubtree(node)) orelse return false;
        try layout.layoutSubtree(self.box_tree, &self.doc, rebuilt);
        return true;
    }

    /// Shifts a retained subtree vertically without rebuilding its boxes.
    pub fn translateLayoutSubtree(self: *Window, node: *dom.Node, dy: f64) bool {
        return self.box_tree.translateSubtree(node, style.LayoutUnit.zero, style.LayoutUnit.fromFloat(dy));
    }

    /// Returns the laid-out per-line text fragment rectangles for `node`
    /// (DOM `Element.getClientRects()` equivalent for wrapped inline links).
    pub fn inlineClientRects(self: *const Window, allocator: std.mem.Allocator, node: *dom.Node) ![]style.Rect {
        const root_box = self.box_tree.find(node) orelse return &.{};
        const text_box = firstTextBox(root_box) orelse return &.{};
        const fragments = text_box.asTextConst().text_fragments;
        if (fragments.len == 0) return &.{};
        const rects = try allocator.alloc(style.Rect, fragments.len);
        for (fragments, 0..) |fragment, i| {
            rects[i] = style.Rect.fromFloats(fragment.x.toFloat(), fragment.y.toFloat(), fragment.width.toFloat(), 1);
        }
        return rects;
    }

    fn firstTextBox(current_box: *const box.LayoutBox) ?*const box.LayoutBox {
        if (current_box.isText()) return current_box;
        var child = current_box.firstChild();
        while (child) |value| : (child = value.nextSibling()) {
            if (firstTextBox(value)) |found| return found;
        }
        return null;
    }

    /// Current arena capacity of the layout tree, for bounding scratch memory.
    pub fn layoutScratchCapacity(self: *const Window) usize {
        return self.box_tree.arena.queryCapacity();
    }

    /// Deepest painted node inside `root`'s subtree at `(col, row)`, or null.
    pub fn hitTestSubtree(self: *const Window, root: *dom.Node, col: usize, row: usize) ?*dom.Node {
        const b = self.box_tree.find(root) orelse return null;
        return hitTestBoxSubtree(b, @floatFromInt(col), @floatFromInt(row), false);
    }

    fn hitTestBoxSubtree(current_box: *const box.LayoutBox, x: f64, y: f64, allow_self: bool) ?*dom.Node {
        if (current_box.kind() == .element and current_box.styleConst().display == .none) return null;
        const inside = rectContainsPoint(current_box.rect, x, y);
        if (current_box.isText()) return if (inside) current_box.owner else null;
        var child = current_box.lastChild();
        while (child) |c| : (child = c.previousSibling()) {
            if (rectContainsPoint(c.rect, x, y)) {
                if (hitTestBoxSubtree(c, x, y, true)) |hit| return hit;
            }
        }
        return if (allow_self and inside) current_box.owner else null;
    }

    fn rectContainsPoint(rect: style.Rect, x: f64, y: f64) bool {
        return rect.floatW() > 0 and rect.floatH() > 0 and
            x >= rect.floatX() and x < rect.floatX() + rect.floatW() and
            y >= rect.floatY() and y < rect.floatY() + rect.floatH();
    }

    pub fn pointerShapes(self: *const Window) bool {
        return self.pointer_shapes;
    }

    /// Records the pointer shape the next render should show. Returns true when
    /// the shape changed, so a host can schedule a redraw.
    pub fn setPointer(self: *Window, shape: Pointer) bool {
        if (self.pointer == shape) return false;
        self.pointer = shape;
        return true;
    }

    /// The last painted document caret, before native view overrides.
    pub fn textCursor(self: *Window) ?screen.TextCursor {
        return switch (self.backing) {
            .tui => |*tui| tui.frame.present().text_cursor,
            .gui => null,
        };
    }

    pub fn grid(self: *Window) *const cell.CellGrid {
        return self.backing.tui.frame.present();
    }

    pub fn testIdsEnabled(self: *const Window) bool {
        return self.doc.testIdsEnabled();
    }

    /// Visible cell rectangles for every attached node carrying `data-testid`.
    /// The window is laid out first. The returned slice is owned by the
    /// caller; `test_id` slices borrow the node attributes.
    pub fn testIdRects(self: *Window, allocator: std.mem.Allocator) ![]TestIdRect {
        if (!self.testIdsEnabled()) return allocator.alloc(TestIdRect, 0);
        try self.ensureLayout();
        const matches = try self.doc.findAllWithAttribute(allocator, dom.test_id_attribute);
        defer allocator.free(matches);
        var result: std.ArrayList(TestIdRect) = .empty;
        errdefer result.deinit(allocator);
        const viewport = style.Rect{
            .x = style.LayoutUnit.zero,
            .y = style.LayoutUnit.zero,
            .w = style.LayoutUnit.fromUsize(self.doc.cols),
            .h = style.LayoutUnit.fromUsize(self.doc.rows),
        };
        for (matches) |match| {
            const layout_box = self.box_tree.find(match.node) orelse continue;
            const rect = style.Rect.intersect(layout_box.clippedRect(), viewport);
            if (rect.isEmpty()) continue;
            const left = @max(@as(i32, 0), rect.x.round());
            const top = @max(@as(i32, 0), rect.y.round());
            const right = @min(@as(i32, @intCast(self.doc.cols)), rect.right().round());
            const bottom = @min(@as(i32, @intCast(self.doc.rows)), rect.bottom().round());
            if (right <= left or bottom <= top) continue;
            try result.append(allocator, .{
                .test_id = match.value,
                .rect = .{
                    .x = @intCast(left),
                    .y = @intCast(top),
                    .right = @intCast(right),
                    .bottom = @intCast(bottom),
                },
            });
        }
        return result.toOwnedSlice(allocator);
    }

    /// Reallocates the double buffers for a new terminal viewport and marks the
    /// box tree dirty. The caller owns the document and should rebuild (or
    /// adjust) its tree afterwards; the next layout pass resolves percentages
    /// and absolute geometry against the new size. The following frame clears
    /// the terminal because a resize may have reflowed the old contents.
    pub fn resize(self: *Window, cols: usize, rows: usize) !void {
        const new_cols = @max(cols, 1);
        const new_rows = @max(rows, 1);
        if (self.backing == .gui) {
            if (new_cols == self.doc.cols and new_rows == self.doc.rows) return;
            const vp = self.doc.viewport;
            self.resizeViewport(style.ViewportMetrics.gui(
                @floatCast(vp.cell_width.toFloat() * @as(f64, @floatFromInt(new_cols))),
                @floatCast(vp.cell_height.toFloat() * @as(f64, @floatFromInt(new_rows))),
                vp.scale_factor,
                @floatCast(vp.cell_width.toFloat()),
                @floatCast(vp.cell_height.toFloat()),
            ));
            return;
        }
        if (new_cols == self.doc.cols and new_rows == self.doc.rows) return;

        var buffers = try frame_mod.Frame.init(self.allocator, new_cols, new_rows);
        errdefer buffers.deinit();
        self.backing.tui.frame.deinit();
        self.backing.tui.frame = buffers;
        self.doc.setViewport(style.ViewportMetrics.tui(new_cols, new_rows));
        self.box_tree.needs_rebuild = true;
        self.box_tree.needs_layout = true;
        self.first_frame = true;
        if (self.hover_point) |point| {
            if (point[0].raw >= self.doc.viewport.width.raw or point[1].raw >= self.doc.viewport.height.raw) {
                self.hover_point = null;
                _ = self.doc.clearHover();
            }
        }
    }

    /// Updates logical viewport dimensions and DPI scale for GUI windows.
    pub fn resizeViewport(self: *Window, metrics: style.ViewportMetrics) void {
        self.doc.setViewport(metrics);
        self.box_tree.needs_rebuild = true;
        self.box_tree.needs_layout = true;
        if (self.hover_point) |point| {
            if (point[0].raw < 0 or point[1].raw < 0 or
                point[0].raw >= metrics.width.raw or point[1].raw >= metrics.height.raw)
            {
                self.hover_point = null;
                _ = self.doc.clearHover();
            }
        }
    }

    /// Frame used by the native host when composing terminal cells with DOM content.
    pub fn frame(self: *Window) *frame_mod.Frame {
        return &self.backing.tui.frame;
    }

    /// Write the composed cell layer. The host can bracket it with image uploads.
    pub fn present(self: *Window, writer: *std.Io.Writer, options: RenderOptions) !void {
        const buffers = self.frame();
        try self.ensureLayout();
        buffers.next.text_cursor = paint.focusedTextCursor(self.box_tree, &self.doc, &buffers.next);
        try ansi.encodeInto(self.allocator, &self.backing.tui.ansi_buf, if (buffers.have_prev) &buffers.prev else null, &buffers.next, .{ .color_depth = self.color_depth, .synchronized = options.synchronized });
        if (self.backing.tui.ansi_buf.items.len != 0) try writer.writeAll(self.backing.tui.ansi_buf.items);
        buffers.swap();
    }

    /// Terminal counterpart of Document.activeModalDialog. True while a modal
    /// DOM layer (such as a dialog or context menu) is mounted on the document.
    pub fn hasModalOverlay(self: *const Window) bool {
        return self.doc.hasModalLayer();
    }

    pub fn addCursorProvider(self: *Window, provider: CursorProvider) !CursorRegistration {
        const id = self.next_cursor_provider_id;
        self.next_cursor_provider_id +%= 1;
        var index: usize = 0;
        while (index < self.cursor_providers.items.len and
            self.cursor_providers.items[index].provider.priority > provider.priority)
        {
            index += 1;
        }
        try self.cursor_providers.insert(self.allocator, index, .{ .id = id, .provider = provider });
        return .{ .id = id };
    }

    pub fn removeCursorProvider(self: *Window, registration: CursorRegistration) void {
        for (self.cursor_providers.items, 0..) |entry, index| {
            if (entry.id == registration.id) {
                _ = self.cursor_providers.orderedRemove(index);
                return;
            }
        }
    }

    /// Resolves the hardware caret from registered providers and the focused DOM
    /// text input. Providers with `priority > 0` run before `textCursor()`;
    /// providers with `priority <= 0` run after it.
    pub fn resolveCursor(self: *Window) ?screen.TextCursor {
        for (self.cursor_providers.items) |entry| {
            if (entry.provider.priority <= 0) break;
            switch (entry.provider.resolve(entry.provider.context)) {
                .pass => {},
                .suppress => return null,
                .caret => |caret| return caret,
            }
        }
        if (self.textCursor()) |caret| return caret;
        for (self.cursor_providers.items) |entry| {
            if (entry.provider.priority > 0) continue;
            switch (entry.provider.resolve(entry.provider.context)) {
                .pass => {},
                .suppress => return null,
                .caret => |caret| return caret,
            }
        }
        return null;
    }

    /// Lays out the current tree and paints it into the next frame without
    /// encoding ANSI. The resulting cells are available through `grid()`.
    pub fn paintFrame(self: *Window) !void {
        self.beginPresentation();
        self.backing.tui.frame.begin();
        try self.paintInto(&self.backing.tui.frame.next);
        self.backing.tui.frame.swap();
    }

    /// Lays out the current tree and records a GUI `DisplayList` owned by the
    /// window. Valid on windows initialized with `initGui`.
    pub fn paintDisplayList(self: *Window) !*const display_list.DisplayList {
        self.beginPresentation();
        try self.paintDisplayListInto(&self.backing.gui.display_list);
        return &self.backing.gui.display_list;
    }

    /// Resolves whether a high-priority cursor provider overrides or suppresses
    /// the DOM caret, or supplies a fallback caret when no DOM text input owns focus.
    fn resolveDisplayListCursor(self: *Window) struct { cursor: ?screen.TextCursor = null, suppressed: bool = false } {
        for (self.cursor_providers.items) |entry| {
            if (entry.provider.priority <= 0) break;
            switch (entry.provider.resolve(entry.provider.context)) {
                .pass => {},
                .suppress => return .{ .suppressed = true },
                .caret => |caret| return .{ .cursor = caret },
            }
        }
        for (self.cursor_providers.items) |entry| {
            if (entry.provider.priority > 0) continue;
            switch (entry.provider.resolve(entry.provider.context)) {
                .pass => {},
                .suppress => return .{ .suppressed = true },
                .caret => |caret| return .{ .cursor = caret },
            }
        }
        return .{};
    }

    /// Logical viewport rectangle of the active caret for OS IME candidate
    /// positioning, checking both DOM `TextInputState` and registered cursor
    /// providers (code editors, integrated terminals).
    pub fn resolveImeCursorRect(self: *Window) ?style.Rect {
        if (self.doc.textInputState()) |state| {
            if (!state.caret_rect.isEmpty()) return state.caret_rect;
        }
        const resolved = self.resolveDisplayListCursor();
        if (resolved.suppressed) return null;
        if (resolved.cursor) |cursor| {
            const cell_w = self.doc.viewport.cell_width;
            const cell_h = self.doc.viewport.cell_height;
            return .{
                .x = cell_w.mulUsize(cursor.col),
                .y = cell_h.mulUsize(cursor.row),
                .w = if (self.doc.viewport.mode == .gui) style.LayoutUnit.fromFloat(2.0) else style.LayoutUnit.one,
                .h = cell_h,
            };
        }
        return null;
    }

    /// Lays out the current tree, resolves hover, and records commands into `target`.
    /// Works for both TUI and GUI windows.
    pub fn paintDisplayListInto(self: *Window, target: *display_list.DisplayList) !void {
        try self.ensureLayout();
        self.resolveHover();
        self.resolveTextInputCaret();
        const resolved = self.resolveDisplayListCursor();
        try paint.paintDisplayListWithCursor(self.box_tree, &self.doc, target, resolved.cursor, resolved.suppressed);
    }

    fn resolveTextInputCaret(self: *Window) void {
        if (self.doc.text_input) |*state| {
            if (self.doc.focusedElement() != state.owner) return;
            if (!state.use_content_offset) return;
            const current = self.box_tree.find(state.owner) orelse return;
            const content = current.contentRect();
            const w = if (self.doc.viewport.mode == .gui)
                style.LayoutUnit.fromFloat(2.0)
            else
                style.LayoutUnit.one;
            const h = if (state.caret_height.raw > 0)
                state.caret_height
            else
                self.doc.viewport.cell_height;
            const centered_y = if (self.doc.viewport.mode == .gui and !current.isText() and current.styleConst().align_items == .center and content.h.raw > h.raw)
                content.h.sub(h).mulFloat(0.5)
            else
                style.LayoutUnit.zero;
            state.caret_rect = .{
                .x = content.x.add(state.caret_offset_x),
                .y = content.y.add(centered_y).add(state.caret_offset_y),
                .w = w,
                .h = h,
            };
        }
    }

    /// Paints this viewport into a host frame with the same dimensions.
    pub fn paintInto(self: *Window, target: *cell.CellGrid) !void {
        std.debug.assert(target.cols == self.doc.cols and target.rows == self.doc.rows);
        try self.ensureLayout();
        self.resolveHover();
        try paint.paintTreeWithBorderCapabilities(self.box_tree, &self.doc, target, self.border_capabilities);
        target.text_cursor = paint.focusedTextCursor(self.box_tree, &self.doc, target);
    }

    /// Paints a mounted element over native cell content in window coordinates.
    pub fn paintElementInto(self: *Window, element: *dom.Node, target: *cell.CellGrid) !void {
        std.debug.assert(element.ownerDocument() == &self.doc);
        try self.ensureLayout();
        self.resolveHover();
        try paint.paintElement(self.box_tree, element, target, self.border_capabilities);
    }

    /// Captures the visible cells of a mounted element into an owned snapshot.
    /// Drag images retain this snapshot instead of borrowing the source node,
    /// which may be replaced or detached while the drag is in progress.
    pub fn captureElement(self: *Window, element: *dom.Node) !cell.CellGrid {
        if (element.ownerDocument() != &self.doc) return error.WrongDocument;
        try self.ensureLayout();
        self.resolveHover();
        const bounds = element.boundingRect();
        const x = bounds.x.snap();
        const y = bounds.y.snap();
        if (x >= self.doc.cols or y >= self.doc.rows) return error.OutOfBounds;
        const width = @min(bounds.w.snap(), self.doc.cols - x);
        const height = @min(bounds.h.snap(), self.doc.rows - y);
        if (width == 0 or height == 0) return error.EmptyElement;

        var scratch = try cell.CellGrid.init(self.allocator, self.doc.cols, self.doc.rows);
        defer scratch.deinit();
        try paint.paintElement(self.box_tree, element, &scratch, self.border_capabilities);

        // Keep the interning tables alive for the cropped snapshot so grapheme
        // clusters and border sets keep their ids after the scratch grid drops.
        var image = try cell.CellGrid.initWithTables(self.allocator, width, height, scratch.borders, scratch.graphemes);
        errdefer image.deinit();
        try image.blitSub(&scratch, 0, 0, x, y, width, height);
        image.text_cursor = null;
        scratch.owns_borders = false;
        scratch.owns_graphemes = false;
        image.owns_borders = true;
        image.owns_graphemes = true;
        return image;
    }

    /// Lays out the current tree, paints it, diffs it against the previous
    /// frame and writes the ANSI delta. An unchanged frame writes nothing.
    pub fn render(self: *Window, writer: *std.Io.Writer, options: RenderOptions) !void {
        return self.renderWithOverlay(writer, options, null);
    }

    /// Like `render`, but lets a host paint a native overlay into the frame
    /// after the tree and before the ANSI diff. The overlay participates in
    /// the same double-buffered frame, so the next frame clears its cells.
    pub fn renderWithOverlay(
        self: *Window,
        writer: *std.Io.Writer,
        options: RenderOptions,
        overlay: ?Overlay,
    ) !void {
        self.beginPresentation();
        if (self.pointer_shapes) try self.pointer_state.update(writer, self.pointer);

        try self.ensureLayout();
        self.resolveHover();
        self.backing.tui.frame.begin();
        try paint.paintTreeWithBorderCapabilities(self.box_tree, &self.doc, &self.backing.tui.frame.next, self.border_capabilities);
        const target = &self.backing.tui.frame.next;
        if (overlay) |value| value.paint(value.context, target);

        // Like TermDOM's Framebuffer, synchronize the prefix with the cells.
        // A resize clear sent on its own can present a blank frame. Painting
        // can also queue image placements that must precede their placeholders.
        const images = self.doc.images.imageRuntime();
        const pending_images = if (images) |runtime| runtime.hasPending() else false;
        const sync_frame = options.synchronized and (self.first_frame or pending_images);
        if (sync_frame) try writer.writeAll("\x1b[?2026h");
        errdefer if (sync_frame) writer.writeAll("\x1b[?2026l") catch {};
        if (self.first_frame) try writer.writeAll("\x1b[2J\x1b[H");
        if (images) |runtime| try runtime.flush(writer);
        try self.present(writer, .{ .synchronized = options.synchronized and !sync_frame });
        self.first_frame = false;
        const cursor = self.resolveCursor();
        if (cursor) |position| {
            // Painting a changed row also moves the terminal's hardware cursor.
            if (self.backing.tui.ansi_buf.items.len != 0 or !std.meta.eql(cursor, self.backing.tui.presented_text_cursor))
                try position.show(writer);
        } else if (self.backing.tui.presented_text_cursor != null) {
            try screen.hideCursor(writer);
        }
        self.backing.tui.presented_text_cursor = cursor;
        if (sync_frame) try writer.writeAll("\x1b[?2026l");
    }

    /// Hit tests a point in logical layout units (cells in TUI, logical px in GUI).
    pub fn elementFromPointLogical(self: *Window, x: style.LayoutUnit, y: style.LayoutUnit) !?*dom.Node {
        try self.ensureLayout();
        return self.box_tree.elementFromPointCached(x, y);
    }

    /// The element under a viewport cell, or null when nothing was hit. The
    /// box tree is rebuilt and solved first when mutations are pending, so a
    /// pointer can be resolved before the next frame is painted. A cell's
    /// center is the point tested.
    pub fn elementFromPoint(self: *Window, col: usize, row: usize) !?*dom.Node {
        const x = style.LayoutUnit.fromUsize(col).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(row).add(style.LayoutUnit.half);
        return self.elementFromPointLogical(x, y);
    }

    pub fn motionTargetAtLogical(self: *Window, x: style.LayoutUnit, y: style.LayoutUnit) !?*dom.Node {
        const vp = self.doc.viewport;
        const in_bounds = x.raw >= 0 and y.raw >= 0 and x.raw < vp.width.raw and y.raw < vp.height.raw;
        const hit = if (in_bounds) try self.elementFromPointLogical(x, y) else null;
        self.hover_point = if (hit != null) .{ x, y } else null;
        return hit;
    }

    /// A mounted view can refine the hit before dispatching a motion
    /// event. Preserve the old hover target until the DOM sees that event.
    pub fn motionTargetAt(self: *Window, col: usize, row: usize) !?*dom.Node {
        const x = style.LayoutUnit.fromUsize(col).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(row).add(style.LayoutUnit.half);
        return self.motionTargetAtLogical(x, y);
    }

    /// WebKit PointerCaptureController::cancelPointer dispatches to the
    /// capture target before boundary events. Cancellation must not commit
    /// a drop or synthesize a click from an outstanding control press.
    pub fn cancelPointer(self: *Window) bool {
        const point = self.hover_point orelse .{ style.LayoutUnit.zero, style.LayoutUnit.zero };
        var event = dom.MouseEvent{
            .kind = .cancel,
            .x = point[0].snap(),
            .y = point[1].snap(),
            .client_x = @floatCast(point[0].toFloat()),
            .client_y = @floatCast(point[1].toFloat()),
            .has_client_coords = self.doc.viewport.mode == .gui,
        };
        return self.dispatchPointerCancel(&event);
    }

    fn dispatchPointerCancel(self: *Window, event: *dom.MouseEvent) bool {
        event.is_trusted = true;
        const capture = self.doc.pointer_capture;
        const dragging = self.doc.text_selection.selection.dragging;
        const changed = capture != null or dragging or self.pressed_control != null or self.doc.hoverTarget() != null or self.pointer != .default;
        const target = capture orelse self.controlNode(self.pressed_control) orelse self.doc.hoverTarget();
        self.doc.pointer_capture = null;
        self.doc.text_selection.selection.dragging = false;
        self.doc.text_selection.suppress_click = false;
        const lifetime = self.doc.currentGeneration();
        if (target) |node| _ = node.retain();
        defer if (lifetime.isCurrent()) {
            if (target) |node| node.release();
        };
        const pressed = self.pressed_control != null;
        self.setPressedControl(null);
        if (capture != null or dragging or pressed) {
            if (target) |node| dispatchWindowMouse(&self.doc, node, event);
        }
        if (lifetime.isCurrent()) @import("dom/event.zig").updateMouseTarget(&self.doc, null, event);
        self.hover_point = null;
        self.pointer = .default;
        return changed;
    }

    /// Routes a viewport mouse event through the hit element's DOM listeners.
    /// Returns whether hover changed, so a host can repaint after idle motion.
    pub fn dispatchMouseAt(self: *Window, event: *dom.MouseEvent) !bool {
        if (event.kind == .cancel) return self.dispatchPointerCancel(event);
        const moving = event.kind == .move;
        if (moving) self.pointer = .default;
        // Pointer capture overrides event targeting, never elementFromPoint.
        // The captured node may be detached by the listener during dispatch.
        if (moving or event.kind == .up) if (self.doc.pointer_capture) |captured| {
            self.setPressedControl(null);
            const changed = moving and self.doc.hoverTarget() != captured;
            dispatchWindowMouse(&self.doc, captured, event);
            if (event.kind == .up) self.doc.pointer_capture = null;
            return changed;
        };
        if (self.hasModalOverlay()) {
            self.setPressedControl(null);
            const backdrop = self.doc.root orelse return false;
            const changed = moving and self.doc.hoverTarget() != backdrop;
            dispatchWindowMouse(&self.doc, backdrop, event);
            return changed;
        }
        const lx = event.logicalX();
        const ly = event.logicalY();
        const hit_node = if (moving) try self.motionTargetAtLogical(lx, ly) else try self.elementFromPointLogical(lx, ly);
        const changed = moving and self.doc.hoverTarget() != hit_node;
        const target = hit_node orelse {
            if (moving) @import("dom/event.zig").updateMouseTarget(&self.doc, null, event);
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
        dispatchWindowMouse(&self.doc, target, event);
        // A control can supply its own cursor during motion. Otherwise use
        // the pointer of the box under the point after the event.
        if (moving and self.pointer == .default)
            self.pointer = (try self.pointerAtLogical(lx, ly)) orelse .default;
        if (control != null and event.button == .left) {
            if (event.kind == .up and std.meta.eql(pressed, control_id)) {
                var click = dom.MouseEvent{
                    .kind = .click,
                    .button = .left,
                    .x = event.x,
                    .y = event.y,
                    .client_x = event.client_x,
                    .client_y = event.client_y,
                    .has_client_coords = event.has_client_coords,
                    .mods = event.mods,
                    .detail = event.detail,
                };
                // A mouseup listener may have removed or replaced the control.
                if (try self.elementFromPointLogical(lx, ly)) |hit| {
                    if (activationControl(hit)) |current| {
                        if (std.meta.eql(controlId(current), pressed.?)) dispatchWindowMouse(&self.doc, current, &click);
                    }
                }
            }
            if (event.kind == .down or event.kind == .up) event.stopPropagation();
        }
        return changed;
    }

    /// A composite that synthesizes clicks for its own content can leave
    /// native controls to dispatchMouseAt's press and release tracking.
    pub fn activationControl(target: *dom.Node) ?*dom.Node {
        var current: ?*dom.Node = target;
        while (current) |node| : (current = node.parent) {
            if (node.isElement() and (node.tag() == .button or node.isCheckbox() or (node.isSummary() and node.isFocusableFlag()))) return node;
        }
        return null;
    }

    const ControlId = union(enum) { id_hash: u64, node: struct { address: *dom.Node, generation: u64 } };

    fn controlNode(self: *Window, id: ?ControlId) ?*dom.Node {
        const control = id orelse return null;
        return if (control == .node and control.node.generation == self.doc.generation) control.node.address else null;
    }

    fn setPressedControl(self: *Window, id: ?ControlId) void {
        if (self.controlNode(id)) |node| _ = node.retain();
        if (self.controlNode(self.pressed_control)) |old| old.release();
        self.pressed_control = id;
    }

    fn controlId(node: *dom.Node) ControlId {
        if (node.getAttribute("id")) |id| return .{ .id_hash = std.hash.Wyhash.hash(0, id) };
        return .{ .node = .{ .address = node, .generation = node.ownerDocument().generation } };
    }

    pub fn pointerAtLogical(self: *Window, x: style.LayoutUnit, y: style.LayoutUnit) !?Pointer {
        try self.ensureLayout();
        return self.box_tree.pointerAtCached(x, y);
    }

    /// The computed mouse pointer shape under a viewport cell, or null when no
    /// box contains it. Style inheritance and hit-test clipping follow
    /// `elementFromPoint`; text nodes report the container's shape.
    pub fn pointerAt(self: *Window, col: usize, row: usize) !?Pointer {
        const x = style.LayoutUnit.fromUsize(col).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(row).add(style.LayoutUnit.half);
        return self.pointerAtLogical(x, y);
    }

    pub fn updateHoverAtLogical(self: *Window, x: style.LayoutUnit, y: style.LayoutUnit) !bool {
        try self.ensureLayout();
        const vp = self.doc.viewport;
        if (x.raw < 0 or y.raw < 0 or x.raw >= vp.width.raw or y.raw >= vp.height.raw) {
            self.hover_point = null;
            return self.doc.clearHover();
        }
        self.hover_point = .{ x, y };
        return self.doc.setHoverTarget(self.box_tree.elementFromPointCached(x, y));
    }

    /// Moves the pointer to a viewport cell and remembers it, so the hover
    /// target can be re-resolved after the tree is rebuilt. Returns whether the
    /// hover target changed. Hover is paint state only and never dirties
    /// layout. A point outside the viewport clears the hover.
    pub fn updateHoverAt(self: *Window, col: usize, row: usize) !bool {
        const x = style.LayoutUnit.fromUsize(col).add(style.LayoutUnit.half);
        const y = style.LayoutUnit.fromUsize(row).add(style.LayoutUnit.half);
        return self.updateHoverAtLogical(x, y);
    }

    /// Clears the stored pointer and the hover target, for a pointer that left
    /// the surface. Returns whether the target changed.
    pub fn clearHover(self: *Window) bool {
        self.hover_point = null;
        return self.doc.clearHover();
    }

    /// Re-resolves the stored pointer position after the document was cleared or
    /// rebuilt under a stationary pointer. No-op without a stored point or when
    /// the current target is still valid.
    fn resolveHover(self: *Window) void {
        const point = self.hover_point orelse return;
        if (self.doc.hover_target != null) return;
        const vp = self.doc.viewport;
        if (point[0].raw < 0 or point[1].raw < 0 or point[0].raw >= vp.width.raw or point[1].raw >= vp.height.raw) {
            _ = self.doc.clearHover();
            return;
        }
        _ = self.doc.setHoverTarget(self.box_tree.elementFromPointCached(point[0], point[1]));
    }

    pub fn ensureLayout(self: *Window) !void {
        var updated = false;
        if (self.box_tree.needs_rebuild) {
            try self.box_tree.rebuild(&self.doc);
            updated = true;
        }
        if (self.box_tree.needs_layout) {
            try layout.layoutTree(self.box_tree, &self.doc);
            updated = true;
        }
        if (updated) self.doc.text_selection.refreshPaint();
    }
};
