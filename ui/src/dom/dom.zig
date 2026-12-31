//! A small DOM-like retained tree for the terminal UI.
//!
//! The link layout follows Lightpanda's Zig DOM:
//! `first_child.?.prev` is the last child, so `lastChild` and `nextSibling` are
//! O(1); detached nodes have null links. Lightpanda uses a contiguous
//! prototype chain because it needs JS/WebIDL interop. We do not, so the node
//! payload is a tagged union instead.
//!
//! Nodes are owned by their tree, by detached builders, and by explicit
//! retain/release pairs. The document is the lifetime boundary on reset.
//!
//! `img` and the built-in `<spinner>` are replaced elements. `Node.setImage`
//! publishes already resolved image content; `Node.setSrc(uri, io)` is the
//! browser path: the document's image store (`ui/src/image/loader.zig`)
//! resolves, reads, fetches and decodes the source off the window thread and
//! the element paints kitty placeholder cells once it is ready. Without
//! content the element paints its `alt` attribute, the way a browser falls
//! back to alt text. A `<spinner>` paints a single-cell activity glyph from
//! its variant table and advances frames through the owning window.

const std = @import("std");
const css = @import("../style/css.zig");
const event = @import("event.zig");
const image_loader = @import("../image/loader.zig");
const kitty = @import("../terminal/image.zig");
const pool = @import("pool.zig");
const spinner_mod = @import("../spinner.zig");
const style_mod = @import("../style/style.zig");
const text_engine_mod = @import("../text/engine.zig");
const cell_shaper_mod = @import("../text/cell_shaper.zig");
const text_width = @import("../text_width.zig");

pub const Style = style_mod.Style;
pub const HoverStyle = style_mod.HoverStyle;
pub const Rect = style_mod.Rect;
pub const Key = event.Key;
pub const KeyKind = event.KeyKind;
pub const KeyEvent = event.KeyEvent;
pub const CompositionEvent = event.CompositionEvent;
pub const CompositionKind = event.CompositionKind;
pub const MouseButton = event.MouseButton;
pub const MouseEvent = event.MouseEvent;
pub const MouseKind = event.MouseKind;
pub const WheelMode = event.WheelMode;
pub const Modifiers = event.Modifiers;
pub const FocusEvent = event.FocusEvent;
pub const Listener = event.Listener;
pub const FocusDirection = event.FocusDirection;
pub const UiEvent = event.UiEvent;
pub const UiEventKind = event.UiEventKind;

pub fn disclosure(open: bool) []const u8 {
    return if (open) "▾ " else "▸ ";
}
pub const quote_prefix = "│ ";
pub const keycap_padding = " ";
pub const QuoteEdges = struct { start: bool = true, end: bool = true };
pub const open_quote = "“";
pub const close_quote = "”";

pub const Tag = enum(u6) {
    div,
    span,
    generic,
    footer,
    img,
    button,
    input,
    select,
    option,
    ul,
    ol,
    li,
    table,
    thead,
    tbody,
    tfoot,
    tr,
    th,
    td,
    caption,
    p,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    blockquote,
    hr,
    br,
    pre,
    code,
    kbd,
    q,
    a,
    strong,
    em,
    del,
    u,
    mark,
    small,
    sup,
    sub,
    dl,
    dt,
    dd,
    details,
    summary,
    spinner,
};

/// Resolved content of an `img` element: the terminal counterpart of a loaded
/// `HTMLImageElement`. `image_id` is the kitty image id that placement cells
/// carry in their foreground color; `width`/`height` are the intrinsic content
/// size in terminal cells (the caller converts the image's pixel size with the
/// terminal cell size).
///
/// An image is only replaced when `image_id` and both dimensions are non-zero.
/// Otherwise the element falls back to its `alt` text, the way a browser shows
/// the alt text of an image that failed to load. The DOM does not fetch or
/// decode images; the host resolves a source, uploads it with
/// `ui.image.Runtime`, and publishes it here with `Node.setImage`.
pub const Image = struct {
    image_id: u32,
    width: usize,
    height: usize,

    pub fn valid(self: Image) bool {
        return self.image_id != 0 and self.width != 0 and self.height != 0;
    }
};

pub const TextStorage = enum(u3) {
    borrowed,
    inline_buf,
    pool_32,
    pool_64,
    pool_128,
    pool_256,
    pool_512,
    heap,
};

pub const StyleStorage = enum(u2) {
    none,
    inline_paint,
    pooled_paint,
    full_style,
};

pub const Text = struct {
    pub const inline_cap: usize = 16;

    storage_data: extern union {
        inline_buf: [inline_cap]u8,
        slice: extern struct {
            ptr: [*]const u8,
            len: usize,
        },
    } = .{ .slice = .{ .ptr = "".ptr, .len = 0 } },
    /// Paint properties carried by the text run (the CSS-class analogue). Both
    /// the editor's class cache and `Node.setStyle` store interned paint styles here.
    paint_ref: ?*const style_mod.PaintStyle = null,
};

const empty_paint_style = style_mod.PaintStyle{};

pub const CheckboxGlyphs = struct {
    checked: []const u8 = "☑",
    unchecked: []const u8 = "☐",
    indeterminate: []const u8 = "⊟",
};

const CheckboxState = struct {
    // Null follows the checked content attribute until the live property is set.
    checked: ?bool = null,
    indeterminate: bool = false,
    glyphs: CheckboxGlyphs = .{},
};

const empty_style = Style{};

const Attribute = struct {
    name: []u8,
    value: []u8,
};

/// The attribute name used by the built-in test-id API. The DOM contains no
/// selector engine, so these attributes are queried directly by name/value.
pub const test_id_attribute = "data-testid";

pub const AttributeMatch = struct {
    node: *Node,
    value: []const u8,
};

pub const Decoration = @import("../render/decoration.zig").Decoration;

/// Cold, rare per-node state pooled separately from `ElementNode` / `TextNode`.
pub const NodeRareData = struct {
    decoration: ?Decoration = null,
    next_free: ?*NodeRareData = null,
    /// Event listeners in registration order. Removing marks an entry removed
    /// instead of shifting the list, so an in-progress dispatch stays valid.
    listeners: std.ArrayList(event.ListenerEntry) = .empty,
    key_default: ?event.KeyDefaultAction = null,
    attributes: std.ArrayList(Attribute) = .empty,
    extra_classes: std.ArrayList(u16) = .empty,
    hover_style: ?HoverStyle = null,
    image: ?Image = null,
    tag_data: ?Element.TagData = null,
    selectable_text_row: ?@import("selection.zig").RowInfo = null,
    projected_text: ?[]u8 = null,
    text_flash: ?@import("selection.zig").Paint = null,
    text_selection: ?@import("selection.zig").Paint = null,
    /// Spilled `tab_index` when outside the inline `i8` range (`-127..127`).
    tab_index: i32 = 0,
    /// Number of non-removed `.capture = true` entries in `listeners`.
    live_capture_count: u16 = 0,

    fn recycle(self: *NodeRareData, doc: *Document) void {
        const alloc = doc.allocator;
        for (self.attributes.items) |attr| {
            alloc.free(attr.name);
            alloc.free(attr.value);
        }
        if (self.tag_data) |data| {
            if (data == .image_key) alloc.free(data.image_key);
            if (data == .table_row) alloc.free(data.table_row.widths);
        }
        self.decoration = null;
        self.hover_style = null;
        self.image = null;
        self.tag_data = null;
        self.selectable_text_row = null;
        if (self.projected_text) |text| alloc.free(text);
        self.projected_text = null;
        if (self.text_flash != null) doc.selected_text_rows -= 1;
        self.text_flash = null;
        if (self.text_selection != null) doc.selected_text_rows -= 1;
        self.text_selection = null;
        self.tab_index = 0;
        doc.active_capture_listeners -= self.live_capture_count;
        self.live_capture_count = 0;

        const max_retain_cap = 16;
        if (self.listeners.capacity > max_retain_cap) {
            self.listeners.deinit(alloc);
            self.listeners = .empty;
        } else {
            self.listeners.clearRetainingCapacity();
        }
        if (self.attributes.capacity > max_retain_cap) {
            self.attributes.deinit(alloc);
            self.attributes = .empty;
        } else {
            self.attributes.clearRetainingCapacity();
        }
        if (self.extra_classes.capacity > max_retain_cap) {
            self.extra_classes.deinit(alloc);
            self.extra_classes = .empty;
        } else {
            self.extra_classes.clearRetainingCapacity();
        }
    }

    fn deinit(self: *NodeRareData, allocator: std.mem.Allocator) void {
        for (self.attributes.items) |attr| {
            allocator.free(attr.name);
            allocator.free(attr.value);
        }
        if (self.tag_data) |data| {
            if (data == .image_key) allocator.free(data.image_key);
            if (data == .table_row) allocator.free(data.table_row.widths);
        }
        if (self.projected_text) |text| allocator.free(text);
        self.listeners.deinit(allocator);
        self.attributes.deinit(allocator);
        self.extra_classes.deinit(allocator);
        self.* = .{};
    }
};

/// Geometry of one visible line from a measured table. Only virtual views
/// need this, ordinary tr elements participate in the enclosing table.
pub const TableRow = struct {
    kind: enum { top, middle, bottom, header, body },
    widths: []const usize,
};

pub const Element = struct {
    /// Tag-specific data lives outside the common node allocation.
    const TagData = union(enum) {
        checkbox: CheckboxState,
        image_key: []u8,
        table_row: TableRow,
        quote_edges: QuoteEdges,
        summary_marker,
        list_marker: @import("../layout/list.zig").Ordinal,
        spinner: spinner_mod.State,
    };

    /// First child in Lightpanda's circular-prev child list (`first_child.?.prev`
    /// points at the last child). Lives on `Element` so leaf `TextNode`s don't pay 8 B.
    first_child: ?*Node = null,
    /// When `style_storage == .inline_paint` (and `class_len == 0`), the 16-byte
    /// union stores a 12-byte `CompactPaint` directly inline with zero pool
    /// allocation. Otherwise `normal.style_ptr` points into `Document.paint_decl_pool`
    /// (`.pooled_paint`) or `Document.style_pool` (`.full_style`), and
    /// `normal.inline_classes` stores up to 4 class IDs.
    payload: extern union {
        normal: extern struct {
            style_ptr: ?*anyopaque,
            inline_classes: [4]u16,
        },
        inline_paint: style_mod.CompactPaint,
    } = .{ .normal = .{ .style_ptr = null, .inline_classes = undefined } },
};

pub const ElementNode = struct {
    node: Node,
    element: Element,
};

pub const TextNode = struct {
    node: Node,
    text: Text,
};

pub const MutationKind = enum { tree, style, text };

/// WebKit-style invalidation: the DOM reports a mutation, and the attached
/// layout context decides which boxes need rebuilding or layout. The document
/// itself stores no layout state.
pub const MutationObserver = struct {
    context: *anyopaque,
    on_mutation: *const fn (context: *anyopaque, node: *Node, kind: MutationKind) void,
    on_reset: ?*const fn (context: *anyopaque) void = null,
    on_hit_test_invalidated: ?*const fn (context: *anyopaque) void = null,

    pub fn notify(self: MutationObserver, node: *Node, kind: MutationKind) void {
        self.on_mutation(self.context, node, kind);
    }
};

/// The owning window listens for spinner activation, variant changes and tree
/// connectivity changes. The window owns frame pacing and presentation.
pub const SpinnerObserver = struct {
    context: *anyopaque,
    changed: *const fn (*anyopaque) void,
};

/// Read-only geometry of the last completed layout. The provider owns the
/// boxes; the document never stores or updates layout rectangles.
pub const GeometryProvider = struct {
    context: *anyopaque,
    bounding_rect: *const fn (context: *anyopaque, node: *const Node) Rect,
    clipped_bounding_rect: ?*const fn (context: *anyopaque, node: *const Node) Rect = null,
    element_from_point: ?*const fn (*anyopaque, usize, usize) ?*Node = null,
    text_column_at: ?*const fn (*anyopaque, *const Node, usize, usize) ?usize = null,
    text_column_at_logical: ?*const fn (*anyopaque, *const Node, style_mod.LayoutUnit, style_mod.LayoutUnit) ?usize = null,
    list_marker: ?*const fn (*anyopaque, *const Node) []const u8 = null,
};

fn removeListenerEntry(entries: *std.ArrayList(event.ListenerEntry), listener: event.Listener) bool {
    for (entries.items) |*entry| {
        if (entry.removed) continue;
        if (entry.listener.eql(listener)) {
            entry.removed = true;
            return true;
        }
    }
    return false;
}

const ElementPool = pool.PageSlabPool(ElementNode, 32, elementPoolNext, elementPoolSetNext);
const TextPool = pool.PageSlabPool(TextNode, 32, textPoolNext, textPoolSetNext);
const PaintDeclPool = pool.SlabPool(style_mod.CompactPaint, 16, 1024);
const StylePool = pool.SlabPool(style_mod.StoredStyle, 16, 512);
const RarePool = pool.IntrusiveSlabPool(NodeRareData, 16, 256, rarePoolNext, rarePoolSetNext);

fn elementPoolNext(item: *ElementNode) ?*ElementNode {
    const next_node = item.node.next orelse return null;
    return @fieldParentPtr("node", next_node);
}

fn elementPoolSetNext(item: *ElementNode, next: ?*ElementNode) void {
    item.node.next = if (next) |n| &n.node else null;
}

fn textPoolNext(item: *TextNode) ?*TextNode {
    const next_node = item.node.next orelse return null;
    return @fieldParentPtr("node", next_node);
}

fn textPoolSetNext(item: *TextNode, next: ?*TextNode) void {
    item.node.next = if (next) |n| &n.node else null;
}

fn rarePoolNext(item: *NodeRareData) ?*NodeRareData {
    return item.next_free;
}

fn rarePoolSetNext(item: *NodeRareData, next: ?*NodeRareData) void {
    item.next_free = next;
}

const max_pool_retain_bytes: usize = 4 * 1024 * 1024;

/// Caret specification published by a focused DOM control (editor, terminal,
/// or custom text input) in its own content-box coordinates.
pub const TextCaret = struct {
    column: usize,
    row: usize = 0,
    shape: style_mod.CursorShape = .bar,
    blinking: bool = true,
};

/// Active text-input & IME composition state published by a focused editable
/// control so native GUI IMEs can anchor candidate popups and query selection.
pub const TextInputState = struct {
    pub const ByteRange = struct { start: usize = 0, end: usize = 0 };

    owner: *Node,
    /// Caret rectangle in viewport logical coordinates (for IME candidate popup
    /// and GUI caret painting).
    caret_rect: style_mod.Rect = .{},
    /// Offset of the caret inside `owner`'s content box. When
    /// `use_content_offset` is true, `Window.paintDisplayListInto` resolves
    /// `caret_rect` from `owner`'s laid-out `contentRect()` after layout.
    caret_offset_x: style_mod.LayoutUnit = style_mod.LayoutUnit.zero,
    caret_offset_y: style_mod.LayoutUnit = style_mod.LayoutUnit.zero,
    caret_height: style_mod.LayoutUnit = style_mod.LayoutUnit.zero,
    use_content_offset: bool = false,
    /// Active marked (preedit) byte range in the control's text, if composing.
    marked_range: ?ByteRange = null,
    /// Current selection byte range in the control's text.
    selected_range: ByteRange = .{},
};

pub const Document = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    element_pool: ElementPool = .{},
    text_pool: TextPool = .{},
    paint_decl_pool: PaintDeclPool = .{},
    style_pool: StylePool = .{},
    rare_pool: RarePool = .{},
    rare_data: std.AutoHashMapUnmanaged(*const Node, *NodeRareData) = .empty,
    pool_32: pool.SlabPool([32]u8, 16, 512) = .{},
    pool_64: pool.SlabPool([64]u8, 16, 512) = .{},
    pool_128: pool.SlabPool([128]u8, 16, 512) = .{},
    pool_256: pool.SlabPool([256]u8, 16, 512) = .{},
    pool_512: pool.SlabPool([512]u8, 16, 512) = .{},
    live_node_count: usize = 0,
    heap_text_count: usize = 0,
    root: ?*Node = null,
    /// The element that owns keyboard focus. Read it through `activeElement`,
    /// which falls back to the root like a browser's body.
    active_element: ?*Node = null,
    /// Terminal controls publish a cell within their own content box.
    /// Painting resolves the position and ancestor clips after layout.
    text_cursor: ?struct {
        owner: *Node,
        column: usize,
        row: usize = 0,
        shape: style_mod.CursorShape = .bar,
        blinking: bool = true,
    } = null,
    /// Logical caret and IME composition state for GUI hosts (`NSTextInputClient`, etc.).
    text_input: ?TextInputState = null,
    /// The element last hit by pointer motion. `Node.isHovered` derives the
    /// CSS-like hover chain from it. Cleared when the node leaves the tree.
    hover_target: ?*Node = null,
    /// Target override for the terminal's one implicit mouse pointer.
    /// Like active_element this is cleared before the target is detached.
    pointer_capture: ?*Node = null,
    text_selection: @import("selection.zig").Controller = .{},
    copy_support: *const @import("selection.zig").CopySupport = &.{},
    selection_clipboard: ?@import("selection.zig").Clipboard = null,
    selected_text_rows: usize = 0,
    /// Count of live `.capture = true` listeners across the document, letting
    /// capture dispatch return in O(1) when none are registered.
    active_capture_listeners: u32 = 0,
    /// Sequential focus navigation starting point: the element a press last
    /// landed on. When nothing is focused, Tab continues in tree order from
    /// this position instead of restarting at the first tab stop. Cleared when
    /// the node leaves the tree or `clear` resets the document.
    focus_start: ?*Node = null,
    /// Incremented when `clear` resets the arena and invalidates every node
    /// pointer. Widgets that retain a node across frames compare it with the
    /// value captured in `build` before dereferencing the node.
    generation: u64 = 1,
    /// Shared text paint values have the same lifetime as their nodes.
    paint_styles: std.AutoHashMapUnmanaged(style_mod.PaintStyle, *const style_mod.PaintStyle) = .empty,
    cols: usize,
    rows: usize,
    /// Viewport metrics and unit conversion scale for the active backend.
    /// In TUI mode this stays synced with `cols` and `rows` (1.0 unit = 1 cell).
    viewport: style_mod.ViewportMetrics = .{},
    tab_size: usize,
    measure_width: *const fn (u21) u2,
    /// Optional non-cell text shaping engine (e.g., CoreText on macOS or the
    /// headless GUI shaper). When null, layout uses the cell-based shaper.
    custom_text_engine: ?text_engine_mod.TextEngine = null,
    /// Default TUI cell-based shaper backing `textEngine()`.
    cell_shaper: cell_shaper_mod.CellShaper = .{},
    /// Interned custom font family names (indices 2+; 0 = system_ui, 1 = monospace).
    /// Survives `clear()` like `class_styles`.
    font_families: std.ArrayList([]u8) = .empty,
    /// Enables `Node.setTestId` and the built-in test-id queries. Disabled by
    /// default so normal hosts create no test-id attribute storage.
    test_ids_enabled: bool = false,
    observer: ?MutationObserver = null,
    window_document: bool = false,
    /// Listeners registered on the document itself. They survive `clear()`,
    /// unlike node listeners, because the document identity outlives its tree.
    document_listeners: std.ArrayList(event.ListenerEntry) = .empty,
    /// Listeners registered on the owning window. The event path invokes the
    /// window outside the document, so they share the document's generation.
    window_listeners: std.ArrayList(event.ListenerEntry) = .empty,
    /// Active DOM modal layers (e.g. Dialog, ContextMenu). Checked by `Window`
    /// so pointer hit testing treats the document as modal without needing a
    /// `CellGrid` overlay callback.
    modal_layers: std.ArrayList(*Node) = .empty,
    /// The owning `ui.Window`, set when that window exposes the document.
    /// Stored without a type dependency so the document stays independent of
    /// window construction; use `ui.windowOf(document)` for the typed view.
    owner_window: ?*anyopaque = null,
    geometry_provider: ?GeometryProvider = null,
    /// Array-backed class stylesheet. Class IDs are indices into this table;
    /// `clear()` keeps it (like a webpage's stylesheets), `deinit` frees it.
    class_styles: css.StyleTable = .{},
    /// Decoded document images and their terminal uploads. Created with the
    /// document, survives `clear()` like the stylesheet, and is fed by
    /// `Node.setSrc`.
    images: *image_loader.Store,
    /// Spinner nodes whose `animate` property is true. They stay registered
    /// while detached so reattachment resumes the same phase; only connected
    /// nodes count as active animations.
    spinner_nodes: std.ArrayList(*Node) = .empty,
    spinner_observer: ?SpinnerObserver = null,

    /// Captures the arena lifetime for owners that span clear(). The document
    /// must outlive the check. One generation covers all of its nodes.
    pub const Generation = struct {
        document: ?*const Document = null,
        value: u64 = 0,

        pub fn isCurrent(self: Generation) bool {
            const doc = self.document orelse return false;
            return doc.generation == self.value;
        }
    };

    pub fn currentGeneration(self: *const Document) Generation {
        return .{ .document = self, .value = self.generation };
    }

    pub const Options = struct {
        cols: usize = 80,
        rows: usize = 24,
        /// Optional explicit viewport metrics (used by GUI backends). When null,
        /// TUI metrics are derived from `cols` and `rows`.
        viewport: ?style_mod.ViewportMetrics = null,
        tab_size: usize = 4,
        measure_width: *const fn (u21) u2 = defaultMeasureWidth,
        /// Kitty runtime used to upload `src` images. Without it (or with a
        /// disabled runtime) the elements paint their `alt` text.
        image_runtime: ?*kitty.Runtime = null,
        /// Base path for relative `src` values (the Markdown document's folder).
        image_base_path: []const u8 = "",
        /// Enable the built-in `Node.setTestId` attribute and queries.
        test_ids: bool = false,
    };

    pub fn setObserver(self: *Document, observer: ?MutationObserver) void {
        self.observer = observer;
    }

    pub fn setGeometryProvider(self: *Document, provider: ?GeometryProvider) void {
        self.geometry_provider = provider;
    }

    pub fn testIdsEnabled(self: *const Document) bool {
        return self.test_ids_enabled;
    }

    pub fn notifyMutation(self: *Document, node: *Node, kind: MutationKind) void {
        if (self.observer) |observer| observer.notify(node, kind);
        // DOM mutations invalidate layout and also need a presented frame;
        // Window.requestPresentation coalesces multiple mutations in a turn.
        if (self.window_document) if (self.defaultView()) |window| window.requestPresentationForMutation();
    }

    pub fn setSpinnerObserver(self: *Document, observer: ?SpinnerObserver) void {
        self.spinner_observer = observer;
    }

    fn notifySpinnerChanged(self: *Document) void {
        if (self.spinner_observer) |observer| observer.changed(observer.context);
    }

    fn notifySpinnerTreeChanged(self: *Document) void {
        if (self.spinner_nodes.items.len != 0) self.notifySpinnerChanged();
    }

    fn removeSpinnerNodeQuiet(self: *Document, node: *Node) bool {
        if (std.mem.indexOfScalar(*Node, self.spinner_nodes.items, node)) |index| {
            _ = self.spinner_nodes.swapRemove(index);
            return true;
        }
        return false;
    }

    fn removeSpinnerNode(self: *Document, node: *Node) void {
        if (self.removeSpinnerNodeQuiet(node)) self.notifySpinnerChanged();
    }

    pub fn hasActiveSpinnerAnimations(self: *const Document) bool {
        const root = self.root orelse return false;
        for (self.spinner_nodes.items) |node| {
            if (!node.isTag(.spinner)) continue;
            const state = node.spinnerStateConst() orelse continue;
            if (state.animate and isAncestorOf(root, node)) return true;
        }
        return false;
    }

    /// Advances every connected spinner by one frame. Returns whether any
    /// spinner advanced, so the host can keep the window's wake armed.
    pub fn advanceSpinnerAnimations(self: *Document) bool {
        const root = self.root orelse return false;
        var advanced = false;
        for (self.spinner_nodes.items) |node| {
            if (!node.isTag(.spinner)) continue;
            const state = node.spinnerStatePtr() orelse continue;
            if (!state.animate or !isAncestorOf(root, node)) continue;
            state.frame = (state.frame + 1) % spinner_mod.frameCount(state.variant);
            advanced = true;
        }
        return advanced;
    }

    /// Appends a class style and returns its class ID.
    pub fn addStyle(self: *Document, style: Style) !u16 {
        const id = try self.class_styles.addStyle(self.allocator, style);
        self.invalidateClassStyles();
        return id;
    }

    /// Copies a class sheet into the document and returns its base class ID.
    /// Re-registering the same range updates it in place, which is how a
    /// themed sheet is refreshed.
    pub fn registerSheet(self: *Document, sheet: css.Sheet) !u16 {
        const base = try self.class_styles.register(self.allocator, sheet);
        self.invalidateClassStyles();
        return base;
    }

    /// The declaration registered for a class ID, or null when unregistered.
    pub fn classStyle(self: *const Document, id: u16) ?Style {
        return self.class_styles.get(id);
    }

    /// Merges class declarations in list order into one declaration.
    pub fn mergedClassStyle(self: *const Document, classes: anytype) Style {
        return css.mergeClasses(&self.class_styles, classes);
    }

    pub fn liveNodeCount(self: *const Document) usize {
        return self.live_node_count;
    }

    /// The computed style of a node, resolving declarations from the root
    /// down. This walks ancestors and is intended for DOM-side checks and
    /// tests, not for box derivation (which threads the parent computed style).
    pub fn computedStyle(self: *const Document, node: *const Node) style_mod.ComputedStyle {
        const parent_style = if (node.parent) |parent| self.computedStyle(parent) else style_mod.ComputedStyle{};
        return switch (node.kind()) {
            .element => blk: {
                const element = node.asElementConst();
                break :blk node.resolveStyle(&parent_style, element);
            },
            .text => parent_style,
        };
    }

    fn invalidateClassStyles(self: *Document) void {
        if (self.root) |root| self.notifyMutation(root, .style);
    }

    pub fn init(allocator: std.mem.Allocator, options: Options) !Document {
        const images = try image_loader.Store.init(allocator, options.image_runtime, options.image_base_path);
        errdefer images.deinit();
        const viewport = options.viewport orelse style_mod.ViewportMetrics.tui(options.cols, options.rows);
        const cols: usize = if (options.viewport != null)
            @intCast(@max(viewport.width.div(viewport.cell_width).floor(), 1))
        else
            @max(options.cols, 1);
        const rows: usize = if (options.viewport != null)
            @intCast(@max(viewport.height.div(viewport.cell_height).floor(), 1))
        else
            @max(options.rows, 1);
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .cols = cols,
            .rows = rows,
            .viewport = viewport,
            .tab_size = @max(options.tab_size, 1),
            .measure_width = options.measure_width,
            .cell_shaper = .{ .measure_width = options.measure_width },
            .test_ids_enabled = options.test_ids,
            .images = images,
        };
    }

    pub fn setTextEngine(self: *Document, engine: ?text_engine_mod.TextEngine) void {
        self.custom_text_engine = engine;
        if (self.root) |root| self.notifyMutation(root, .style);
    }

    pub fn customTextEngine(self: *const Document) ?text_engine_mod.TextEngine {
        return self.custom_text_engine;
    }

    pub fn textEngine(self: *Document) text_engine_mod.TextEngine {
        if (self.custom_text_engine) |engine| return engine;
        self.cell_shaper.measure_width = self.measure_width;
        return self.cell_shaper.textEngine();
    }

    pub fn measureTextLogical(self: *const Document, font: text_engine_mod.FontDesc, text: []const u8) style_mod.LayoutUnit {
        if (self.custom_text_engine) |engine| return engine.measureSpan(font, text);
        return style_mod.LayoutUnit.fromUsize(self.measureText(text));
    }

    pub fn setViewport(self: *Document, metrics: style_mod.ViewportMetrics) void {
        self.viewport = metrics;
        if (metrics.mode == .tui) {
            self.cols = @max(metrics.width.snap(), 1);
            self.rows = @max(metrics.height.snap(), 1);
        } else {
            self.cols = @intCast(@max(metrics.width.div(metrics.cell_width).floor(), 1));
            self.rows = @intCast(@max(metrics.height.div(metrics.cell_height).floor(), 1));
        }
    }

    /// True when the active backend can display decoded images (either a GUI
    /// texture renderer or a kitty-capable terminal runtime).
    pub fn supportsImages(self: *const Document) bool {
        if (self.viewport.mode == .gui) return true;
        return self.images.isSinkEnabled();
    }

    /// Registers (or looks up) a custom font family name and returns its ID.
    /// Built-in `.system_ui` (0) and `.monospace` (1) are always reserved.
    pub fn registerFontFamily(self: *Document, name: []const u8) !style_mod.FontFamilyId {
        for (self.font_families.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, name)) return @enumFromInt(@as(u16, @intCast(i + 2)));
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.font_families.append(self.allocator, owned);
        return @enumFromInt(@as(u16, @intCast(self.font_families.items.len + 1)));
    }

    pub fn fontFamilyName(self: *const Document, id: style_mod.FontFamilyId) ?[]const u8 {
        const raw = @intFromEnum(id);
        if (raw < 2) return null;
        const idx = raw - 2;
        if (idx >= self.font_families.items.len) return null;
        return self.font_families.items[idx];
    }

    pub fn deinit(self: *Document) void {
        self.text_selection.flash.cancel();
        self.spinner_observer = null;
        self.spinner_nodes.deinit(self.allocator);
        self.generation +%= 1;
        self.freeExternalPayloads();
        for (self.font_families.items) |name| self.allocator.free(name);
        self.font_families.deinit(self.allocator);
        self.rare_data.deinit(self.allocator);
        self.element_pool.deinit(self.allocator);
        self.text_pool.deinit(self.allocator);
        self.paint_decl_pool.deinit(self.allocator);
        self.style_pool.deinit(self.allocator);
        self.rare_pool.deinit(self.allocator);
        self.pool_32.deinit(self.allocator);
        self.pool_64.deinit(self.allocator);
        self.pool_128.deinit(self.allocator);
        self.pool_256.deinit(self.allocator);
        self.pool_512.deinit(self.allocator);
        self.document_listeners.deinit(self.allocator);
        self.window_listeners.deinit(self.allocator);
        self.modal_layers.deinit(self.allocator);
        self.images.deinit();
        self.class_styles.deinit(self.allocator);
        self.arena.deinit();
    }

    pub fn hasModalLayer(self: *const Document) bool {
        return self.modal_layers.items.len > 0;
    }

    pub fn addModalLayer(self: *Document, node: *Node) !void {
        for (self.modal_layers.items) |existing| {
            if (existing == node) return;
        }
        try self.modal_layers.append(self.allocator, node);
    }

    pub fn removeModalLayer(self: *Document, node: *Node) void {
        for (self.modal_layers.items, 0..) |existing, index| {
            if (existing == node) {
                _ = self.modal_layers.orderedRemove(index);
                return;
            }
        }
    }

    /// Attaches or replaces the kitty runtime used for `src` images. The store
    /// drops previously uploaded images because a different runtime owns a
    /// different id space.
    pub fn setImageRuntime(self: *Document, runtime: ?*kitty.Runtime) void {
        self.images.setRuntime(runtime);
    }

    pub fn imageRuntime(self: *const Document) ?*kitty.Runtime {
        return self.images.imageRuntime();
    }

    /// Sets the base path for relative `src` values. Cached sources are
    /// dropped because their resolved keys change.
    pub fn setImageBasePath(self: *Document, base_path: []const u8) !void {
        try self.images.setBasePath(base_path);
    }

    /// Drops every node, listener and focus pointer while keeping the viewport
    /// settings and the arena's capacity. Callers must not use any node pointer
    /// handed out before the call; build a new tree and `setRoot` it.
    ///
    /// Nodes detached earlier in this generation are also invalidated.
    pub fn clear(self: *Document) void {
        self.text_selection.flash.cancel();
        if (self.spinner_nodes.items.len != 0) {
            self.spinner_nodes.clearRetainingCapacity();
            self.notifySpinnerChanged();
        }
        self.generation +%= 1;
        if (self.observer) |observer| if (observer.on_reset) |reset| reset(observer.context);
        self.freeExternalPayloads();
        self.rare_data.clearRetainingCapacity();
        self.element_pool.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.text_pool.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.paint_decl_pool.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.style_pool.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.rare_pool.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.pool_32.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.pool_64.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.pool_128.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.pool_256.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.pool_512.resetRetainingCapacity(self.allocator, max_pool_retain_bytes);
        self.paint_styles = .empty;
        _ = self.arena.reset(.retain_capacity);
        self.root = null;
        self.active_element = null;
        self.text_cursor = null;
        self.text_input = null;
        self.hover_target = null;
        self.modal_layers.clearRetainingCapacity();
        self.pointer_capture = null;
        self.text_selection = .{};
        self.selected_text_rows = 0;
        self.active_capture_listeners = 0;
        self.focus_start = null;
        self.live_node_count = 0;
        self.heap_text_count = 0;
    }

    fn freeExternalPayloads(self: *Document) void {
        for (self.rare_pool.slabs.items) |slab| {
            for (slab.items[0..slab.used]) |*rare| {
                rare.deinit(self.allocator);
            }
        }
        if (self.heap_text_count > 0) {
            for (self.text_pool.chunks.items) |chunk| {
                for (0..chunk.used_pages) |p| {
                    for (chunk.pageItems(p)) |*slot| {
                        self.freeHeapTextSlot(slot);
                    }
                }
                if (chunk.page_used > 0) {
                    for (chunk.pageItems(chunk.used_pages)[0..chunk.page_used]) |*slot| {
                        self.freeHeapTextSlot(slot);
                    }
                }
            }
        }
    }

    fn freeHeapTextSlot(self: *Document, slot: *TextNode) void {
        if (!slot.node.bits.in_use) return;
        var tb = slot.node.textBits();
        if (tb.storage == .heap) {
            const slice = slot.text.storage_data.slice;
            self.allocator.free(slice.ptr[0..slice.len]);
            tb.storage = .borrowed;
            slot.node.setTextBits(tb);
        }
    }

    fn releaseTextStorage(self: *Document, node: *Node, text: *Text) void {
        var tb = node.textBits();
        switch (tb.storage) {
            .borrowed, .inline_buf => {},
            .pool_32 => {
                const ptr: *[32]u8 = @ptrCast(@alignCast(@constCast(text.storage_data.slice.ptr)));
                self.pool_32.destroy(ptr);
            },
            .pool_64 => {
                const ptr: *[64]u8 = @ptrCast(@alignCast(@constCast(text.storage_data.slice.ptr)));
                self.pool_64.destroy(ptr);
            },
            .pool_128 => {
                const ptr: *[128]u8 = @ptrCast(@alignCast(@constCast(text.storage_data.slice.ptr)));
                self.pool_128.destroy(ptr);
            },
            .pool_256 => {
                const ptr: *[256]u8 = @ptrCast(@alignCast(@constCast(text.storage_data.slice.ptr)));
                self.pool_256.destroy(ptr);
            },
            .pool_512 => {
                const ptr: *[512]u8 = @ptrCast(@alignCast(@constCast(text.storage_data.slice.ptr)));
                self.pool_512.destroy(ptr);
            },
            .heap => {
                const slice = text.storage_data.slice;
                self.allocator.free(slice.ptr[0..slice.len]);
                self.heap_text_count -= 1;
            },
        }
        tb.storage = .borrowed;
        tb.inline_len = 0;
        node.setTextBits(tb);
        text.storage_data = .{ .slice = .{ .ptr = "".ptr, .len = 0 } };
    }

    fn setHoverChain(node: ?*Node, value: bool) void {
        var current = node;
        while (current) |n| : (current = n.parent) {
            n.bits.is_hovered = value;
        }
    }

    /// Clears the hover target when it lies inside `subtree` (inclusive),
    /// before the subtree is unlinked.
    fn clearHoverWithin(self: *Document, subtree: *Node) void {
        if (!subtree.bits.is_hovered) return;
        _ = self.setHoverTarget(null);
    }

    /// Clears hover after the root changed, when the target is no longer
    /// connected to the new tree.
    fn clearDetachedHover(self: *Document) void {
        if (self.pointer_capture) |target| {
            if (self.root == null or !isAncestorOf(self.root.?, target)) self.pointer_capture = null;
        }
        if (self.text_selection.scope) |scope| {
            if (self.root == null or !isAncestorOf(self.root.?, scope)) self.text_selection.clear();
        }
        if (self.hover_target == null) return;
        const root = self.root orelse {
            _ = self.setHoverTarget(null);
            return;
        };
        if (!root.bits.is_hovered) _ = self.setHoverTarget(null);
    }

    /// Applies the HTML select reset algorithm for an option that entered a
    /// select: a newly selected option wins over its siblings, and a
    /// single-select that still has no selected option selects its first
    /// enabled option. This is the DOM's own behavior; no widget drives it.
    fn didInsertNode(self: *Document, node: *Node) void {
        _ = self;
        const parent = node.parent orelse return;
        if (!parent.isSelect() or !node.isOption()) return;
        if (node.isSelected()) {
            if (parent.isSingleSelect()) _ = parent.clearSelectedExcept(node);
            return;
        }
        _ = parent.resetSelectSelection();
    }

    /// Applies the same reset algorithm after an option left a select. Removing
    /// the selected option leaves a single-select with no selected option, so
    /// the next enabled option is selected, as browsers do.
    fn didRemoveNode(self: *Document, node: *Node, old_parent: *Node) void {
        _ = self;
        if (!old_parent.isSelect() or !node.isOption()) return;
        _ = old_parent.resetSelectSelection();
    }

    pub fn internPaint(self: *Document, value: style_mod.PaintStyle) !*const style_mod.PaintStyle {
        const arena = self.arena.allocator();
        if (self.paint_styles.get(value)) |existing| return existing;
        try self.paint_styles.ensureUnusedCapacity(arena, 1);
        const copy = try arena.create(style_mod.PaintStyle);
        copy.* = value;
        self.paint_styles.putAssumeCapacity(value, copy);
        return copy;
    }

    pub fn createElement(self: *Document, tag: Tag) !*Node {
        const wrapper = try self.element_pool.create(self.allocator, self);
        const eb = ElementBits{
            .tag = tag,
            .focusable = tag == .summary,
        };
        wrapper.* = .{
            .node = .{
                .bits = .{
                    .kind = .element,
                    .payload = @bitCast(eb),
                },
            },
            .element = .{},
        };
        self.live_node_count += 1;
        return &wrapper.node;
    }

    pub fn createText(self: *Document, data: []const u8) !*Node {
        const node = try self.createTextBorrowed("");
        errdefer node.remove();
        try node.setTextOwned(data);
        return node;
    }

    /// The caller keeps the bytes valid until the text is replaced or released.
    pub fn createTextBorrowed(self: *Document, data: []const u8) !*Node {
        const wrapper = try self.text_pool.create(self.allocator, self);
        const tb = TextBits{ .storage = .borrowed };
        wrapper.* = .{
            .node = .{
                .bits = .{
                    .kind = .text,
                    .payload = @bitCast(tb),
                },
            },
            .text = .{
                .storage_data = .{ .slice = .{ .ptr = data.ptr, .len = data.len } },
            },
        };
        self.live_node_count += 1;
        return &wrapper.node;
    }

    fn nextInTree(node: *Node, root: *Node) ?*Node {
        if (node.firstChild()) |child| return child;
        var current = node;
        while (current != root) {
            if (current.nextSibling()) |sibling| return sibling;
            current = current.parent orelse break;
        }
        return null;
    }

    /// First element with `name=value` in document tree preorder. Detached
    /// trees and text nodes are ignored. The node pointer is borrowed.
    pub fn findByAttribute(self: *const Document, name: []const u8, value: []const u8) ?*Node {
        const root = self.root orelse return null;
        var current: ?*Node = root;
        while (current) |node| : (current = nextInTree(node, root)) {
            if (node.bits.kind != .element) continue;
            if (node.getAttribute(name)) |actual| {
                if (std.mem.eql(u8, actual, value)) return node;
            }
        }
        return null;
    }

    fn collectAttributeMatches(
        self: *const Document,
        allocator: std.mem.Allocator,
        name: []const u8,
        value: ?[]const u8,
        out: anytype,
    ) !void {
        const root = self.root orelse return;
        var current: ?*Node = root;
        while (current) |node| : (current = nextInTree(node, root)) {
            if (node.bits.kind != .element) continue;
            const actual = node.getAttribute(name) orelse continue;
            if (value) |wanted| if (!std.mem.eql(u8, actual, wanted)) continue;
            try out.append(allocator, .{ .node = node, .value = actual });
        }
    }

    /// Every element with `name=value` in tree preorder. Nodes and values are
    /// borrowed; the returned slice is owned by the caller.
    pub fn findAllByAttribute(self: *const Document, allocator: std.mem.Allocator, name: []const u8, value: []const u8) ![]*Node {
        var matches: std.ArrayList(AttributeMatch) = .empty;
        defer matches.deinit(allocator);
        try self.collectAttributeMatches(allocator, name, value, &matches);
        const result = try allocator.alloc(*Node, matches.items.len);
        for (matches.items, 0..) |match, index| result[index] = match.node;
        return result;
    }

    /// Every element carrying `name`, with its value, in tree preorder.
    pub fn findAllWithAttribute(self: *const Document, allocator: std.mem.Allocator, name: []const u8) ![]AttributeMatch {
        var matches: std.ArrayList(AttributeMatch) = .empty;
        errdefer matches.deinit(allocator);
        try self.collectAttributeMatches(allocator, name, null, &matches);
        return matches.toOwnedSlice(allocator);
    }

    /// Built-in test-id lookup. Disabled documents find nothing.
    pub fn findByTestId(self: *const Document, id: []const u8) ?*Node {
        if (!self.test_ids_enabled) return null;
        return self.findByAttribute(test_id_attribute, id);
    }

    /// Built-in test-id lookup. Disabled documents return an empty owned slice.
    pub fn findAllByTestId(self: *const Document, allocator: std.mem.Allocator, id: []const u8) ![]*Node {
        if (!self.test_ids_enabled) return allocator.alloc(*Node, 0);
        return self.findAllByAttribute(allocator, test_id_attribute, id);
    }

    pub fn setRoot(self: *Document, root: *Node) void {
        std.debug.assert(root.ownerDocument() == self);
        const previous = self.root;
        if (root.parent) |parent| _ = parent.detachChild(root, true);
        root.bits.awaiting_insertion = false;
        self.root = root;
        event.clearDetachedFocus(self);
        self.clearDetachedHover();
        if (previous) |old| if (old != root) old.collectIfUnowned();
        self.notifyMutation(root, .tree);
        self.notifySpinnerTreeChanged();
    }

    /// The element last hit by pointer motion, or null when the pointer is not
    /// over the document tree. `Node.isHovered` derives the hover chain (the
    /// target and its ancestors) from it.
    pub fn hoverTarget(self: *const Document) ?*Node {
        return self.hover_target;
    }

    /// Sets the pointer target. Returns whether it changed. This only changes
    /// paint state: it never dirties or re-runs layout. A host that repaints
    /// the tree later must do so itself.
    pub fn setHoverTarget(self: *Document, target: ?*Node) bool {
        if (self.hover_target == target) return false;
        setHoverChain(self.hover_target, false);
        self.hover_target = target;
        setHoverChain(target, true);
        return true;
    }

    /// Clears the pointer target. Returns whether it changed.
    pub fn clearHover(self: *Document) bool {
        return self.setHoverTarget(null);
    }

    pub fn clearTextCursor(self: *Document, owner: *Node) void {
        if (self.text_cursor) |cursor| {
            if (cursor.owner == owner) self.text_cursor = null;
        }
    }

    pub fn setTextCaret(self: *Document, owner: *Node, caret: ?TextCaret) void {
        if (caret) |value| {
            self.text_cursor = .{
                .owner = owner,
                .column = value.column,
                .row = value.row,
                .shape = value.shape,
                .blinking = value.blinking,
            };
        } else {
            self.clearTextCursor(owner);
        }
    }

    pub fn setTextInputState(self: *Document, state: ?TextInputState) void {
        self.text_input = state;
    }

    pub fn clearTextInputState(self: *Document, owner: *const Node) void {
        if (self.text_input) |state| {
            if (state.owner == owner) self.text_input = null;
        }
    }

    pub fn textInputState(self: *const Document) ?TextInputState {
        return self.text_input;
    }

    /// The focused element, or the root when nothing is focused. Browsers
    /// return the body in the same situation; our root viewport is that
    /// fallback. Use `focusedElement` when "nothing focused" must be distinct.
    /// Registers a listener on the document itself.
    pub fn addEventListener(self: *Document, listener: event.Listener) !void {
        try self.document_listeners.append(self.allocator, .{ .listener = listener });
    }

    /// Removes the first equal document listener.
    pub fn removeEventListener(self: *Document, listener: event.Listener) bool {
        return removeListenerEntry(&self.document_listeners, listener);
    }

    /// Registers a listener on the window that owns this document.
    pub fn addWindowEventListener(self: *Document, listener: event.Listener) !void {
        try self.window_listeners.append(self.allocator, .{ .listener = listener });
    }

    /// Removes the first equal window listener.
    pub fn removeWindowEventListener(self: *Document, listener: event.Listener) bool {
        return removeListenerEntry(&self.window_listeners, listener);
    }

    /// The terminal viewport root serves as the document body. It stays the
    /// same node for the lifetime of the document's tree.
    pub fn body(self: *const Document) ?*Node {
        return self.root;
    }

    pub fn activeElement(self: *const Document) ?*Node {
        return event.activeElement(self);
    }

    /// Hit tests a viewport cell against the current layout.
    pub fn elementFromPoint(self: *const Document, col: usize, row: usize) ?*Node {
        const geometry = self.geometry_provider orelse return null;
        const hit = geometry.element_from_point orelse return null;
        return hit(geometry.context, col, row);
    }

    pub fn defaultView(self: *Document) ?*@import("../window.zig").Window {
        if (!self.window_document) return null;
        return @alignCast(@fieldParentPtr("doc", self));
    }

    /// The focused element, or null when focus is on the document root/body.
    pub fn focusedElement(self: *const Document) ?*Node {
        return self.active_element;
    }

    /// Moves keyboard focus. Returns false when the node is not a connected,
    /// rendered, `focusable` element.
    pub fn focus(self: *Document, node: *Node) bool {
        return event.focus(self, node);
    }

    /// Clears keyboard focus, firing blur/focusout on the active element.
    pub fn blur(self: *Document) void {
        event.blur(self);
    }

    /// Moves focus to the next or previous tab stop.
    pub fn moveFocus(self: *Document, direction: FocusDirection) bool {
        return event.moveFocus(self, direction);
    }

    /// Move within a host-owned native focus scope; unlike isolated document
    /// navigation, reaching an edge yields to the enclosing focus owner.
    pub fn moveFocusWithin(self: *Document, scope: *Node, direction: FocusDirection) bool {
        return event.moveFocusWithin(self, scope, direction);
    }

    /// Enter a native scope from an adjacent container at its first or last
    /// sequential focus stop, ignoring the previous mouse starting point.
    pub fn focusScopeEdge(self: *Document, scope: *Node, direction: FocusDirection) bool {
        return event.focusScopeEdge(self, scope, direction);
    }

    /// Dispatch a decoded key to the active element with a non-wrapping
    /// scope for the Tab default action. Explicit listener handling is
    /// unchanged; false means the enclosing host may advance focus.
    pub fn dispatchEventInFocusScope(self: *Document, key_event: *KeyEvent, scope: *Node) bool {
        return event.dispatchEventInFocusScope(self, key_event, scope);
    }

    /// Dispatches a synthetic key event. The target is `activeElement()`.
    pub fn dispatchKey(self: *Document, key: Key, mods: Modifiers) KeyEvent {
        return event.dispatchKey(self, key, mods);
    }

    /// Dispatches a synthetic key-up event. The target is `activeElement()`.
    pub fn dispatchKeyUp(self: *Document, key: Key, mods: Modifiers) KeyEvent {
        return event.dispatchKeyUp(self, key, mods);
    }

    /// Dispatches an IME composition event (`start`, `update`, `end`).
    pub fn dispatchComposition(self: *Document, comp_event: *CompositionEvent) bool {
        return event.dispatchComposition(self, comp_event);
    }

    /// Dispatches an existing event object, resetting its propagation flags.
    pub fn dispatchEvent(self: *Document, key_event: *KeyEvent) void {
        event.dispatchEvent(self, key_event);
    }

    /// Dispatches a mouse event at an already hit-tested target. A non-canceled
    /// press focuses the nearest focusable ancestor, or blurs.
    pub fn dispatchMouse(self: *Document, target: *Node, mouse_event: *MouseEvent) void {
        event.dispatchMouse(self, target, mouse_event);
    }

    pub fn measureText(self: *const Document, text: []const u8) usize {
        var width: usize = 0;
        if (self.measure_width == defaultMeasureWidth) {
            // `text_width` parses tab stops and folds combining marks, flags and
            // emoji ZWJ sequences into one grapheme cluster.
            return text_width.textWithTabSize(text, self.tab_size);
        }
        var offset: usize = 0;
        while (offset < text.len) {
            const decoded = decodeAt(text, offset);
            if (decoded.cp == '\t') {
                const next = nextTabStop(width, self.tab_size);
                width = next;
            } else {
                width += self.measure_width(decoded.cp);
            }
            offset += decoded.len;
        }
        return width;
    }
};

pub const NodeBits = packed struct(u64) {
    refs: u21 = 0,
    awaiting_insertion: bool = true,
    in_use: bool = true,
    kind: Node.Kind = .element,
    has_rare: bool = false,
    is_hovered: bool = false,
    has_listeners: bool = false,
    has_hover_style: bool = false,
    payload: u36 = 0,
};

const class_len_spilled: u3 = 7;
const tab_index_spilled: i8 = std.math.minInt(i8);

pub const ElementBits = packed struct(u36) {
    tag: Tag = .div,
    class_len: u3 = 0,
    inline_display: u4 = 0,
    inline_visibility: u2 = 0,
    style_mask: style_mod.StyleMask = .{},
    style_storage: StyleStorage = .none,
    selected: bool = false,
    focusable: bool = false,
    pointer_events: bool = true,
    tab_index_small: i8 = 0,
};

pub const TextBits = packed struct(u36) {
    storage: TextStorage = .borrowed,
    inline_len: u5 = 0,
    white_space: u3 = 0,
    word_break: u3 = 0,
    overflow_wrap: u2 = 0,
    _reserved: u20 = 0,
};

pub const Node = struct {
    pub const Kind = enum(u1) { element, text };

    parent: ?*Node = null,
    next: ?*Node = null,
    prev: ?*Node = null,
    // Ownership, kind, rare-data presence, and subclass flags packed into one word.
    bits: NodeBits = .{},

    pub inline fn ownerDocument(self: *const Node) *Document {
        return @ptrCast(@alignCast(ElementPool.ownerOf(self)));
    }

    pub inline fn kind(self: *const Node) Kind {
        return self.bits.kind;
    }

    inline fn elementBits(self: *const Node) ElementBits {
        std.debug.assert(self.bits.kind == .element);
        return @bitCast(self.bits.payload);
    }

    inline fn setElementBits(self: *Node, eb: ElementBits) void {
        std.debug.assert(self.bits.kind == .element);
        self.bits.payload = @bitCast(eb);
    }

    inline fn textBits(self: *const Node) TextBits {
        std.debug.assert(self.bits.kind == .text);
        return @bitCast(self.bits.payload);
    }

    inline fn setTextBits(self: *Node, tb: TextBits) void {
        std.debug.assert(self.bits.kind == .text);
        self.bits.payload = @bitCast(tb);
    }

    pub inline fn tag(self: *const Node) Tag {
        return self.elementBits().tag;
    }

    pub inline fn isFocusableFlag(self: *const Node) bool {
        return self.bits.kind == .element and self.elementBits().focusable;
    }

    pub inline fn setFocusable(self: *Node, value: bool) void {
        if (self.bits.kind != .element) return;
        var eb = self.elementBits();
        eb.focusable = value;
        self.setElementBits(eb);
    }

    pub inline fn pointerEvents(self: *const Node) bool {
        return self.bits.kind == .element and self.elementBits().pointer_events;
    }

    pub inline fn isSelected(self: *const Node) bool {
        return self.bits.kind == .element and self.elementBits().selected;
    }

    pub inline fn setSelected(self: *Node, value: bool) void {
        if (self.bits.kind != .element) return;
        var eb = self.elementBits();
        eb.selected = value;
        self.setElementBits(eb);
    }

    pub inline fn classCount(self: *const Node) u3 {
        if (self.bits.kind != .element) return 0;
        return self.elementBits().class_len;
    }

    pub inline fn styleStorage(self: *const Node) StyleStorage {
        if (self.bits.kind != .element) return .none;
        return self.elementBits().style_storage;
    }

    pub inline fn styleMask(self: *const Node) style_mod.StyleMask {
        if (self.bits.kind != .element) return .{};
        return self.elementBits().style_mask;
    }

    pub fn tabIndex(self: *const Node) i32 {
        if (self.bits.kind != .element) return 0;
        const small = self.elementBits().tab_index_small;
        if (small != tab_index_spilled) return small;
        const rare = self.rareData() orelse return 0;
        return rare.tab_index;
    }

    pub fn setTabIndex(self: *Node, value: i32) !void {
        if (self.bits.kind != .element) return;
        var eb = self.elementBits();
        if (value > tab_index_spilled and value <= std.math.maxInt(i8)) {
            eb.tab_index_small = @intCast(value);
            self.setElementBits(eb);
            if (self.rareData()) |rare| rare.tab_index = 0;
        } else {
            const rare = try self.ensureRare();
            rare.tab_index = value;
            eb.tab_index_small = tab_index_spilled;
            self.setElementBits(eb);
        }
    }

    pub inline fn hasRareData(self: *const Node) bool {
        return self.bits.has_rare;
    }

    pub fn rareData(self: *const Node) ?*NodeRareData {
        if (!self.bits.has_rare) return null;
        return self.ownerDocument().rare_data.get(self);
    }

    pub inline fn textData(self: *const Node) []const u8 {
        const text = self.asTextConst();
        const tb = self.textBits();
        if (tb.storage == .inline_buf) return text.storage_data.inline_buf[0..tb.inline_len];
        return text.storage_data.slice.ptr[0..text.storage_data.slice.len];
    }

    pub inline fn textStorage(self: *const Node) TextStorage {
        return self.textBits().storage;
    }

    pub inline fn inlineDisplay(self: *const Node) ?style_mod.Display {
        const raw = self.elementBits().inline_display;
        if (raw == 0) return null;
        return @fromBackingInt(@intCast(raw - 1));
    }

    inline fn encodeDisplay(value: ?style_mod.Display) u4 {
        return if (value) |d| @as(u4, @backingInt(d)) + 1 else 0;
    }

    pub inline fn inlineVisibility(self: *const Node) ?style_mod.Visibility {
        const raw = self.elementBits().inline_visibility;
        if (raw == 0) return null;
        return @fromBackingInt(@intCast(raw - 1));
    }

    inline fn encodeVisibility(value: ?style_mod.Visibility) u2 {
        return if (value) |v| @as(u2, @backingInt(v)) + 1 else 0;
    }

    inline fn setTextFlowBits(self: *Node, flow: style_mod.TextFlow) void {
        var tb = self.textBits();
        tb.white_space = if (flow.white_space) |v| @as(u3, @backingInt(v)) + 1 else 0;
        tb.word_break = if (flow.word_break) |v| @as(u3, @backingInt(v)) + 1 else 0;
        tb.overflow_wrap = if (flow.overflow_wrap) |v| @as(u2, @backingInt(v)) + 1 else 0;
        self.setTextBits(tb);
    }

    /// Border box from the last completed layout. Callers requiring current
    /// geometry must first ensure layout (e.g. Surface.ensureLayout).
    /// Detached nodes and nodes without an attached box return an empty rect.
    pub fn boundingRect(self: *const Node) Rect {
        const provider = self.attachedGeometryProvider() orelse return .{};
        return provider.bounding_rect(provider.context, self);
    }

    /// Border box after ancestor overflow clips, without accounting for
    /// overlapping siblings. Uses the same completed layout as boundingRect.
    pub fn clippedBoundingRect(self: *const Node) Rect {
        const provider = self.attachedGeometryProvider() orelse return .{};
        const rect = provider.clipped_bounding_rect orelse provider.bounding_rect;
        return rect(provider.context, self);
    }

    fn attachedGeometryProvider(self: *const Node) ?GeometryProvider {
        const doc = self.ownerDocument();
        const root = doc.root orelse return null;
        if (!root.contains(self)) return null;
        return doc.geometry_provider;
    }

    /// Map a cell in the last layout to a column in this block's inline text.
    pub fn textColumnAt(self: *const Node, col: usize, row: usize) ?usize {
        const provider = self.ownerDocument().geometry_provider orelse return null;
        const hit = provider.text_column_at orelse return null;
        return hit(provider.context, self, col, row);
    }

    /// Map a logical viewport coordinate (GUI pixels) to a grapheme column in
    /// this block's inline text using the active `TextEngine`.
    pub fn textColumnAtLogical(self: *const Node, x: style_mod.LayoutUnit, y: style_mod.LayoutUnit) ?usize {
        const provider = self.ownerDocument().geometry_provider orelse return null;
        const hit = provider.text_column_at_logical orelse return null;
        return hit(provider.context, self, x, y);
    }

    /// Generated marker from the last layout, separate from DOM textContent.
    pub fn listMarker(self: *const Node) []const u8 {
        const provider = self.ownerDocument().geometry_provider orelse return "";
        const get = provider.list_marker orelse return "";
        return get(provider.context, self);
    }

    /// An independent strong reference, valid until the document resets.
    pub fn retain(self: *Node) *Node {
        self.bits.refs = std.math.add(u21, self.bits.refs, 1) catch @panic("DOM node reference count overflow");
        return self;
    }

    /// Balances one successful retain(). The node may be freed by this call.
    pub fn release(self: *Node) void {
        std.debug.assert(self.bits.refs != 0);
        self.bits.refs -= 1;
        if (self.bits.refs == 0 and self.parent == null and !self.bits.awaiting_insertion) {
            self.collectCold();
        }
    }

    fn collectIfUnowned(self: *Node) void {
        if (self.parent == null and !self.bits.awaiting_insertion and self.bits.refs == 0) {
            self.collectCold();
        }
    }

    noinline fn collectCold(self: *Node) void {
        @branchHint(.cold);
        const doc = self.ownerDocument();
        if (doc.root == self) return;

        // Iterative collection using `next` as an intrusive stack to avoid
        // recursion overhead and stack overflow on deep subtrees.
        var stack: ?*Node = self;
        self.next = null;
        while (stack) |current| {
            stack = current.next;
            current.next = null;

            if (current.bits.kind == .element) {
                const elem = current.asElement();
                var child = elem.first_child;
                elem.first_child = null;
                while (child) |c| {
                    const next_sibling = c.next;
                    c.parent = null;
                    c.prev = null;
                    c.next = null;
                    if (c.bits.refs == 0 and !c.bits.awaiting_insertion and doc.root != c) {
                        c.next = stack;
                        stack = c;
                    }
                    child = next_sibling;
                }
            }

            if (current.bits.is_hovered) _ = doc.setHoverTarget(null);
            if (doc.text_selection.scope == current) doc.text_selection = .{};
            if (doc.focus_start == current) doc.focus_start = null;
            if (doc.active_element == current) doc.active_element = null;
            if (doc.pointer_capture == current) doc.pointer_capture = null;
            doc.clearTextCursor(current);
            current.destroyToPool(doc);
        }
    }

    fn destroyToPool(self: *Node, doc: *Document) void {
        if (self.isTag(.spinner)) doc.removeSpinnerNode(self);
        if (self.bits.has_rare) {
            if (doc.rare_data.fetchRemove(self)) |entry| {
                entry.value.recycle(doc);
                doc.rare_pool.destroy(entry.value);
            }
            self.bits.has_rare = false;
        }
        self.bits.has_listeners = false;
        self.bits.has_hover_style = false;
        self.bits.is_hovered = false;
        self.bits.in_use = false;
        doc.live_node_count -= 1;
        switch (self.bits.kind) {
            .element => {
                const wrapper: *ElementNode = @fieldParentPtr("node", self);
                self.releaseInlineStyle(doc, &wrapper.element);
                doc.element_pool.destroy(wrapper);
            },
            .text => {
                const wrapper: *TextNode = @fieldParentPtr("node", self);
                doc.releaseTextStorage(self, &wrapper.text);
                doc.text_pool.destroy(wrapper);
            },
        }
    }

    fn releaseInlineStyle(self: *Node, doc: *Document, element: *Element) void {
        var eb = self.elementBits();
        switch (eb.style_storage) {
            .none => return,
            .inline_paint => {
                element.payload = .{ .normal = .{ .style_ptr = null, .inline_classes = undefined } };
            },
            .pooled_paint => {
                const ptr: *style_mod.CompactPaint = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                doc.paint_decl_pool.destroy(ptr);
                element.payload.normal.style_ptr = null;
            },
            .full_style => {
                const ptr: *style_mod.StoredStyle = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                doc.style_pool.destroy(ptr);
                element.payload.normal.style_ptr = null;
            },
        }
        eb.style_storage = .none;
        eb.style_mask = .{};
        eb.inline_display = 0;
        eb.inline_visibility = 0;
        self.setElementBits(eb);
    }

    fn ensureRare(self: *Node) !*NodeRareData {
        const doc = self.ownerDocument();
        if (self.bits.has_rare) return doc.rare_data.get(self).?;
        const rare = try doc.rare_pool.createInit(doc.allocator, .{});
        errdefer doc.rare_pool.destroy(rare);
        try doc.rare_data.put(doc.allocator, self, rare);
        self.bits.has_rare = true;
        return rare;
    }

    /// A control owns its editing default for the lifetime of its element.
    pub fn setKeyDefaultAction(self: *Node, action: event.KeyDefaultAction) !void {
        (try self.ensureRare()).key_default = action;
    }

    pub fn clearKeyDefaultAction(self: *Node) void {
        if (self.rareData()) |rare| rare.key_default = null;
    }

    pub inline fn hasListeners(self: *const Node) bool {
        return self.bits.has_listeners;
    }

    pub fn listenerItems(self: *const Node) []const event.ListenerEntry {
        if (!self.bits.has_listeners and !self.bits.has_rare) return &.{};
        const rare = self.rareData() orelse return &.{};
        return rare.listeners.items;
    }

    /// Element.setPointerCapture for the terminal's single mouse stream.
    /// Called by a press listener. There are no touch IDs or pointer lock.
    pub fn setPointerCapture(self: *Node) !void {
        const doc = self.ownerDocument();
        const root = doc.root orelse return error.InvalidState;
        if (!self.isElement() or !isAncestorOf(root, self)) return error.InvalidState;
        doc.pointer_capture = self;
    }

    pub fn hasPointerCapture(self: *const Node) bool {
        return self.ownerDocument().pointer_capture == self;
    }

    pub fn releasePointerCapture(self: *Node) void {
        if (self.hasPointerCapture()) self.ownerDocument().pointer_capture = null;
    }

    /// Dispatch a synthetic key at this node, returning false when canceled.
    pub fn dispatchEvent(self: *Node, key_event: *KeyEvent) bool {
        return event.dispatchSyntheticKey(self, key_event);
    }

    /// Registers a listener. Adding is O(1) amortized; dispatch walks the list
    /// in registration order.
    pub fn addEventListener(self: *Node, listener: Listener) !void {
        const rare = try self.ensureRare();
        const doc = self.ownerDocument();
        try rare.listeners.append(
            doc.allocator,
            .{ .listener = listener },
        );
        self.bits.has_listeners = true;
        if (listener.capture) {
            rare.live_capture_count += 1;
            doc.active_capture_listeners += 1;
        }
    }

    /// Removes the first listener equal to `listener`; returns whether one was
    /// found. The entry stays in the list as a tombstone so a dispatch that is
    /// already walking it remains safe and does not invoke it.
    pub fn removeEventListener(self: *Node, listener: Listener) bool {
        if (!self.bits.has_listeners) return false;
        const rare = self.rareData() orelse return false;
        for (rare.listeners.items) |*entry| {
            if (entry.removed) continue;
            if (entry.listener.eql(listener)) {
                entry.removed = true;
                if (entry.listener.capture) {
                    rare.live_capture_count -= 1;
                    self.ownerDocument().active_capture_listeners -= 1;
                }
                var any_live = false;
                for (rare.listeners.items) |other| {
                    if (!other.removed) {
                        any_live = true;
                        break;
                    }
                }
                self.bits.has_listeners = any_live;
                return true;
            }
        }
        return false;
    }

    /// Makes this node the active element when it is focusable and connected.
    pub fn focus(self: *Node) bool {
        return self.ownerDocument().focus(self);
    }

    /// Clears focus when this node is the active element.
    pub fn blur(self: *Node) void {
        const doc = self.ownerDocument();
        if (doc.active_element == self) doc.blur();
    }

    /// Whether this node can take focus right now.
    pub fn isFocusable(self: *const Node) bool {
        return event.canFocus(self.ownerDocument(), self);
    }

    pub fn isElement(self: *const Node) bool {
        return self.bits.kind == .element;
    }

    pub fn asElement(self: *Node) *Element {
        std.debug.assert(self.bits.kind == .element);
        const wrapper: *ElementNode = @fieldParentPtr("node", self);
        return &wrapper.element;
    }

    pub fn asElementConst(self: *const Node) *const Element {
        std.debug.assert(self.bits.kind == .element);
        const wrapper: *const ElementNode = @fieldParentPtr("node", self);
        return &wrapper.element;
    }

    pub fn asText(self: *Node) *Text {
        std.debug.assert(self.bits.kind == .text);
        const wrapper: *TextNode = @fieldParentPtr("node", self);
        return &wrapper.text;
    }

    pub fn asTextConst(self: *const Node) *const Text {
        std.debug.assert(self.bits.kind == .text);
        const wrapper: *const TextNode = @fieldParentPtr("node", self);
        return &wrapper.text;
    }

    pub fn clearTextSelection(self: *Node) void {
        self.ownerDocument().text_selection.detach(self);
    }

    pub fn hasTextSelection(self: *const Node) bool {
        return self.ownerDocument().text_selection.hasSelectionWithin(self);
    }

    pub fn setSelectableTextRow(self: *Node, info: @import("selection.zig").RowInfo) !void {
        (try self.ensureRare()).selectable_text_row = info;
    }

    /// Virtual rows can include generated columns absent from textContent.
    /// Retain the logical row for hit testing and selection until recycled.
    pub fn setProjectedText(self: *Node, value: []const u8) !void {
        const rare = try self.ensureRare();
        const allocator = self.ownerDocument().allocator;
        const owned = try allocator.dupe(u8, value);
        if (rare.projected_text) |old| allocator.free(old);
        rare.projected_text = owned;
    }

    pub fn projectedText(self: *const Node) ?[]const u8 {
        return if (self.rareData()) |rare| rare.projected_text else null;
    }

    pub fn isSelectableTextRow(self: *const Node) bool {
        return self.selectableTextRowInfo() != null;
    }

    pub fn selectableTextRowInfo(self: *const Node) ?@import("selection.zig").RowInfo {
        return if (self.rareData()) |rare| rare.selectable_text_row else null;
    }

    pub fn setTextSelection(self: *Node, selection: ?@import("selection.zig").Paint) void {
        if (self.rareData()) |rare| {
            const doc = self.ownerDocument();
            if (rare.text_selection == null and selection != null) doc.selected_text_rows += 1;
            if (rare.text_selection != null and selection == null) doc.selected_text_rows -= 1;
            rare.text_selection = selection;
        }
    }

    pub fn setTextFlash(self: *Node, flash: ?@import("selection.zig").Paint) void {
        const rare = self.rareData() orelse if (flash != null) self.ensureRare() catch return else return;
        const doc = self.ownerDocument();
        if (rare.text_flash == null and flash != null) doc.selected_text_rows += 1;
        if (rare.text_flash != null and flash == null) doc.selected_text_rows -= 1;
        rare.text_flash = flash;
    }

    pub fn textSelection(self: *const Node) ?@import("selection.zig").Paint {
        return if (self.rareData()) |rare| rare.text_selection else null;
    }

    pub fn hoverStyle(self: *const Node) ?HoverStyle {
        if (!self.bits.has_hover_style) return null;
        const rare = self.rareData() orelse return null;
        return rare.hover_style;
    }

    /// Sets the paint-only style applied while this element is hovered, or
    /// clears it with `null`. Text nodes do not take hover styles (hit testing
    /// retargets their cells to the parent element). Hover is applied by the
    /// painter from the live DOM, so this needs no mutation notification and
    /// never invalidates layout.
    pub fn setHoverStyle(self: *Node, value: ?HoverStyle) !void {
        if (self.bits.kind != .element) return;
        if (value == null) {
            self.bits.has_hover_style = false;
            if (self.rareData()) |rare| rare.hover_style = null;
            return;
        }
        (try self.ensureRare()).hover_style = value;
        self.bits.has_hover_style = true;
    }

    /// Whether this node is in the current hover chain: the pointer target
    /// itself or one of its ancestors (CSS `:hover` semantics). Maintained as
    /// a 1-bit flag on `Node.bits` for O(1) checks during paint and traversal.
    pub inline fn isHovered(self: *const Node) bool {
        return self.bits.is_hovered;
    }

    /// The computed style for this node and its ancestor declarations. Walks
    /// to the root, so prefer box styles inside layout/paint hot paths.
    /// Terminal user-agent defaults, applied before authored classes and
    /// inline declarations. WebKit html.css lengths map to whole cells.
    pub fn resolveStyle(self: *const Node, parent_style: *const style_mod.ComputedStyle, element: *const Element) style_mod.ComputedStyle {
        const eb = self.elementBits();
        const doc = self.ownerDocument();
        const metrics = doc.viewport;
        var result = style_mod.ComputedStyle.initialFromParent(parent_style, defaultDisplay(eb.tag));
        switch (eb.tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                result.setBold(true);
                if (metrics.mode == .gui) {
                    result.font_weight = .bold;
                    result.font_size = switch (eb.tag) {
                        .h1 => 24.0,
                        .h2 => 20.0,
                        .h3 => 17.0,
                        .h4 => 15.0,
                        .h5 => 13.0,
                        .h6 => 12.0,
                        else => result.font_size,
                    };
                }
            },
            .strong, .dt => {
                result.setBold(true);
                if (metrics.mode == .gui) result.font_weight = .bold;
            },
            .th, .td => {
                if (eb.tag == .th) {
                    result.setBold(true);
                    if (metrics.mode == .gui) result.font_weight = .bold;
                }
                if (metrics.mode != .gui) {
                    result.padding.left = metrics.cell_width;
                    result.padding.right = metrics.cell_width;
                }
            },
            .a => {
                result.pointer = .pointer;
            },
            .em => {
                result.setItalic(true);
                if (metrics.mode == .gui) result.font_style = .italic;
            },
            .u => result.setUnderline(true),
            .del => result.setStrikethrough(true),
            .small => result.setDimFlag(true),
            .pre => {
                result.white_space = .pre;
                if (metrics.mode == .gui) result.font_family = .monospace;
            },
            .code => {
                if (metrics.mode == .gui) result.font_family = .monospace;
            },
            .caption => result.text_align = .center,
            .blockquote, .dd => result.padding.left = metrics.cell_width.mulInt(2),

            .kbd => {
                result.padding.left = metrics.cell_width.mulUsize(keycap_padding.len);
                result.padding.right = result.padding.left;
                if (metrics.mode == .gui) result.font_family = .monospace;
            },
            .hr => result.dims.set(.height, .{ .cells = style_mod.LayoutUnit.one }),
            else => {},
        }
        if (self.isSummary() or self.hasSummaryMarker()) {
            result.padding.left = metrics.cell_width.mulInt(2);
            result.pointer = .pointer;
        }
        result = css.applyClassesWithMetrics(result, &doc.class_styles, self.classList(), metrics);
        switch (eb.style_storage) {
            .none => {},
            .inline_paint => element.payload.inline_paint.applyTo(&result),
            .pooled_paint => {
                const ptr: *const style_mod.CompactPaint = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                ptr.applyTo(&result);
            },
            .full_style => {
                const ptr: *const style_mod.StoredStyle = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                ptr.applyToMaskedWithMetrics(eb.style_mask, &result, metrics);
            },
        }
        return result;
    }

    pub fn isTag(self: *const Node, expected: Tag) bool {
        return self.bits.kind == .element and self.elementBits().tag == expected;
    }

    pub fn hiddenByDisclosure(self: *const Node) bool {
        const parent_node = self.parent orelse return false;
        return parent_node.isTag(.details) and parent_node.getAttribute("open") == null and !self.isSummary();
    }

    pub fn isSummary(self: *const Node) bool {
        if (!self.isTag(.summary)) return false;
        const parent_node = self.parent orelse return false;
        if (!parent_node.isTag(.details)) return false;
        var child = parent_node.firstChild();
        while (child) |node| : (child = node.nextSibling()) {
            if (node.isTag(.summary)) return node == self;
        }
        return false;
    }

    pub fn computedStyle(self: *const Node) style_mod.ComputedStyle {
        return self.ownerDocument().computedStyle(self);
    }

    /// The element's computed `display`, including class declarations and its
    /// tag's initial value. `display` is not inherited; an ancestor
    /// `display: none` is checked by walking the chain.
    pub fn declaredDisplay(self: *const Node) style_mod.Display {
        return switch (self.bits.kind) {
            .element => css.resolveDisplayFrom(
                &self.ownerDocument().class_styles,
                self.classList(),
                self.inlineDisplay(),
                defaultDisplay(self.elementBits().tag),
            ),
            .text => .inline_,
        };
    }

    /// The inherited `visibility`, including class declarations.
    pub fn computedVisibility(self: *const Node) style_mod.Visibility {
        const doc = self.ownerDocument();
        var current: ?*const Node = self;
        while (current) |node| : (current = node.parent) {
            switch (node.bits.kind) {
                .element => {
                    if (css.resolveOwnVisibilityFrom(
                        &doc.class_styles,
                        node.classList(),
                        node.inlineVisibility(),
                    )) |visibility| return visibility;
                },
                .text => {},
            }
        }
        return .visible;
    }

    /// Inline `user-select` declaration on an element, or null when unset.
    pub inline fn inlineUserSelect(self: *const Node) ?style_mod.UserSelect {
        if (self.bits.kind != .element) return null;
        const eb = self.elementBits();
        if (eb.style_storage != .full_style or !eb.style_mask.other) return null;
        const ptr: *const style_mod.StoredStyle = @ptrCast(@alignCast(self.asElementConst().payload.normal.style_ptr.?));
        return ptr.declaredUserSelect();
    }

    /// Own authored `user-select` on an element (inline over class), or null
    /// when unspecified so the caller inherits from the parent.
    pub inline fn ownUserSelect(self: *const Node, doc: *const Document) ?style_mod.UserSelect {
        if (self.bits.kind != .element) return null;
        return css.resolveOwnUserSelect(&doc.class_styles, self.classList(), self.inlineUserSelect());
    }

    /// The inherited `user-select`, resolving only the single property up the
    /// ancestor chain without computing a full `ComputedStyle`.
    pub fn computedUserSelect(self: *const Node) style_mod.UserSelect {
        const doc = self.ownerDocument();
        var current: ?*const Node = self;
        while (current) |node| : (current = node.parent) {
            if (node.ownUserSelect(doc)) |user_select| return user_select;
        }
        return .none;
    }

    fn setTextOwned(self: *Node, data: []const u8) !void {
        const text = self.asText();
        const doc = self.ownerDocument();
        if (data.len == 0) {
            doc.releaseTextStorage(self, text);
            return;
        }
        if (data.len <= Text.inline_cap) {
            var tmp: [Text.inline_cap]u8 = undefined;
            @memcpy(tmp[0..data.len], data);
            doc.releaseTextStorage(self, text);
            @memcpy(text.storage_data.inline_buf[0..data.len], tmp[0..data.len]);
            var tb = self.textBits();
            tb.storage = .inline_buf;
            tb.inline_len = @intCast(data.len);
            self.setTextBits(tb);
            return;
        }
        if (data.len <= 32) {
            const slot = try doc.pool_32.create(doc.allocator);
            @memcpy(slot[0..data.len], data);
            doc.releaseTextStorage(self, text);
            text.storage_data = .{ .slice = .{ .ptr = slot, .len = data.len } };
            var tb = self.textBits();
            tb.storage = .pool_32;
            tb.inline_len = 0;
            self.setTextBits(tb);
            return;
        }
        if (data.len <= 64) {
            const slot = try doc.pool_64.create(doc.allocator);
            @memcpy(slot[0..data.len], data);
            doc.releaseTextStorage(self, text);
            text.storage_data = .{ .slice = .{ .ptr = slot, .len = data.len } };
            var tb = self.textBits();
            tb.storage = .pool_64;
            tb.inline_len = 0;
            self.setTextBits(tb);
            return;
        }
        if (data.len <= 128) {
            const slot = try doc.pool_128.create(doc.allocator);
            @memcpy(slot[0..data.len], data);
            doc.releaseTextStorage(self, text);
            text.storage_data = .{ .slice = .{ .ptr = slot, .len = data.len } };
            var tb = self.textBits();
            tb.storage = .pool_128;
            tb.inline_len = 0;
            self.setTextBits(tb);
            return;
        }
        if (data.len <= 256) {
            const slot = try doc.pool_256.create(doc.allocator);
            @memcpy(slot[0..data.len], data);
            doc.releaseTextStorage(self, text);
            text.storage_data = .{ .slice = .{ .ptr = slot, .len = data.len } };
            var tb = self.textBits();
            tb.storage = .pool_256;
            tb.inline_len = 0;
            self.setTextBits(tb);
            return;
        }
        if (data.len <= 512) {
            const slot = try doc.pool_512.create(doc.allocator);
            @memcpy(slot[0..data.len], data);
            doc.releaseTextStorage(self, text);
            text.storage_data = .{ .slice = .{ .ptr = slot, .len = data.len } };
            var tb = self.textBits();
            tb.storage = .pool_512;
            tb.inline_len = 0;
            self.setTextBits(tb);
            return;
        }
        const copy = try doc.allocator.dupe(u8, data);
        doc.releaseTextStorage(self, text);
        doc.heap_text_count += 1;
        text.storage_data = .{ .slice = .{ .ptr = copy.ptr, .len = copy.len } };
        var tb = self.textBits();
        tb.storage = .heap;
        tb.inline_len = 0;
        self.setTextBits(tb);
    }

    /// Borrows bytes until the text is replaced or the document resets.
    pub fn setTextBorrowed(self: *Node, data: []const u8) void {
        const doc = self.ownerDocument();
        switch (self.bits.kind) {
            .text => {
                const text = self.asText();
                doc.releaseTextStorage(self, text);
                text.storage_data = .{ .slice = .{ .ptr = data.ptr, .len = data.len } };
            },
            .element => {},
        }
        doc.notifyMutation(self, .text);
    }

    fn writeElementStyle(self: *Node, doc: *Document, value: Style) !void {
        const element = self.asElement();
        var eb = self.elementBits();
        const mask = value.computeMask();
        if (mask.isEmpty()) {
            self.releaseInlineStyle(doc, element);
            return;
        }
        if (mask.isPaintOnly()) {
            const compact = style_mod.CompactPaint.fromStyle(value);
            if (eb.class_len == 0) {
                switch (eb.style_storage) {
                    .none, .inline_paint => {},
                    .pooled_paint => {
                        const ptr: *style_mod.CompactPaint = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                        doc.paint_decl_pool.destroy(ptr);
                    },
                    .full_style => {
                        const ptr: *style_mod.StoredStyle = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                        doc.style_pool.destroy(ptr);
                    },
                }
                element.payload = .{ .inline_paint = compact };
                eb.style_storage = .inline_paint;
            } else {
                const ptr: *style_mod.CompactPaint = switch (eb.style_storage) {
                    .pooled_paint => @ptrCast(@alignCast(element.payload.normal.style_ptr.?)),
                    .full_style => blk: {
                        const old: *style_mod.StoredStyle = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                        const fresh = try doc.paint_decl_pool.create(doc.allocator);
                        doc.style_pool.destroy(old);
                        element.payload.normal.style_ptr = fresh;
                        break :blk fresh;
                    },
                    .none, .inline_paint => blk: {
                        const fresh = try doc.paint_decl_pool.create(doc.allocator);
                        element.payload.normal.style_ptr = fresh;
                        break :blk fresh;
                    },
                };
                ptr.* = compact;
                eb.style_storage = .pooled_paint;
            }
            eb.style_mask = mask;
            eb.inline_display = 0;
            eb.inline_visibility = 0;
            self.setElementBits(eb);
            return;
        }

        const stored = style_mod.StoredStyle.fromStyle(value);
        const ptr: *style_mod.StoredStyle = switch (eb.style_storage) {
            .full_style => @ptrCast(@alignCast(element.payload.normal.style_ptr.?)),
            .pooled_paint => blk: {
                const old: *style_mod.CompactPaint = @ptrCast(@alignCast(element.payload.normal.style_ptr.?));
                const fresh = try doc.style_pool.create(doc.allocator);
                doc.paint_decl_pool.destroy(old);
                element.payload.normal.style_ptr = fresh;
                break :blk fresh;
            },
            .inline_paint => blk: {
                const fresh = try doc.style_pool.create(doc.allocator);
                element.payload = .{ .normal = .{ .style_ptr = fresh, .inline_classes = undefined } };
                break :blk fresh;
            },
            .none => blk: {
                const fresh = try doc.style_pool.create(doc.allocator);
                element.payload.normal.style_ptr = fresh;
                break :blk fresh;
            },
        };
        ptr.* = stored;
        eb.style_storage = .full_style;
        eb.style_mask = mask;
        eb.inline_display = encodeDisplay(value.display);
        eb.inline_visibility = encodeVisibility(value.visibility);
        self.setElementBits(eb);
    }

    pub fn setStyle(self: *Node, value: Style) !void {
        const doc = self.ownerDocument();
        switch (self.bits.kind) {
            .element => try self.writeElementStyle(doc, value),
            .text => {
                const text = self.asText();
                const paint = style_mod.paintStyleOf(value);
                text.paint_ref = if (std.meta.eql(paint, empty_paint_style)) null else try doc.internPaint(paint);
                self.setTextFlowBits(style_mod.textFlowOf(value));
            },
        }
        doc.notifyMutation(self, .style);
    }

    /// Updates one inline style field on an element without notifying mutation observers.
    pub fn setStyleField(
        self: *Node,
        comptime field: std.meta.FieldEnum(Style),
        value: @FieldType(Style, @tagName(field)),
    ) !void {
        if (self.bits.kind != .element) return;
        if (self.elementBits().style_storage == .none and value == null) return;
        var current = self.style();
        @field(current, @tagName(field)) = value;
        try self.writeElementStyle(self.ownerDocument(), current);
    }

    /// Shares a paint style object with a text node (the editor's class-cache
    /// fast path). No allocation: the cache owns the style.
    pub fn setPaintRef(self: *Node, value: *const style_mod.PaintStyle) void {
        switch (self.bits.kind) {
            .text => self.asText().paint_ref = value,
            .element => {},
        }
        self.ownerDocument().notifyMutation(self, .style);
    }

    /// The ordinal is supplied by a virtual list whose siblings may be offscreen.
    pub fn setListOrdinal(self: *Node, ordinal: @import("../layout/list.zig").Ordinal) !void {
        const rare = try self.ensureRare();
        std.debug.assert(rare.tag_data == null or rare.tag_data.? == .list_marker);
        rare.tag_data = .{ .list_marker = ordinal };
        self.ownerDocument().notifyMutation(self, .style);
    }

    pub fn listOrdinal(self: *const Node) ?@import("../layout/list.zig").Ordinal {
        const rare = self.rareData() orelse return null;
        const data = rare.tag_data orelse return null;
        return if (data == .list_marker) data.list_marker else null;
    }

    /// A virtual summary uses display:contents and projects its marker
    /// onto the first visible line only when that line starts the summary.
    pub fn setSummaryMarker(self: *Node) !void {
        const rare = try self.ensureRare();
        std.debug.assert(rare.tag_data == null or rare.tag_data.? == .summary_marker);
        rare.tag_data = .summary_marker;
        self.ownerDocument().notifyMutation(self, .style);
    }

    fn hasSummaryMarker(self: *const Node) bool {
        const rare = self.rareData() orelse return false;
        const data = rare.tag_data orelse return false;
        return data == .summary_marker;
    }

    pub fn summaryOwner(self: *const Node) ?*const Node {
        if (self.isSummary()) return self.parent;
        if (!self.hasSummaryMarker()) return null;
        var parent_node = self.parent;
        while (parent_node) |node| : (parent_node = node.parent) {
            if (node.isSummary()) return node.parent;
        }
        return null;
    }

    /// Virtualized inline fragments only generate quotes at their true ends.
    pub fn setQuoteEdges(self: *Node, edges: QuoteEdges) !void {
        std.debug.assert(self.isTag(.q));
        (try self.ensureRare()).tag_data = .{ .quote_edges = edges };
        self.ownerDocument().notifyMutation(self, .style);
    }

    pub fn quoteEdges(self: *const Node) QuoteEdges {
        const rare = self.rareData() orelse return .{};
        const data = rare.tag_data orelse return .{};
        return if (data == .quote_edges) data.quote_edges else .{};
    }

    pub fn setTableRow(self: *Node, row: TableRow) !void {
        std.debug.assert(self.isTag(.tr));
        const doc = self.ownerDocument();
        const rare = try self.ensureRare();
        const widths = try doc.allocator.dupe(usize, row.widths);
        if (self.tableRow()) |old| doc.allocator.free(old.widths);
        rare.tag_data = .{ .table_row = .{ .kind = row.kind, .widths = widths } };
        doc.notifyMutation(self, .style);
    }

    pub fn tableRow(self: *const Node) ?TableRow {
        const rare = self.rareData() orelse return null;
        const data = rare.tag_data orelse return null;
        return if (data == .table_row) data.table_row else null;
    }

    pub fn imageKey(self: *const Node) ?[]const u8 {
        const rare = self.rareData() orelse return null;
        const data = rare.tag_data orelse return null;
        return if (data == .image_key) data.image_key else null;
    }

    /// Loads an `img` element's source the way a browser does: the document's
    /// image store resolves `src` against the base path, reads or fetches it
    /// with `io`, decodes it, and the element paints it once ready. `io` is the
    /// owner-thread `ui.WorkerIo` for asynchronous loads; a plain `std.Io`
    /// performs the load inline. Unsupported or failed sources keep the `alt`
    /// text.
    pub fn setSrc(self: *Node, src: []const u8, io: std.Io) !void {
        if (self.bits.kind != .element) return error.NotElement;
        if (self.elementBits().tag != .img) return error.NotImage;
        const document = self.ownerDocument();
        const key = document.images.keyFor(src) catch null;
        if (key) |resolved| {
            const rare = try self.ensureRare();
            const copy = try document.allocator.dupe(u8, resolved);
            if (rare.tag_data) |existing| {
                if (existing == .image_key) document.allocator.free(existing.image_key);
            }
            rare.tag_data = .{ .image_key = copy };
            _ = document.images.request(src, io);
        } else if (self.rareData()) |rare| {
            if (rare.tag_data) |existing| {
                if (existing == .image_key) document.allocator.free(existing.image_key);
            }
            rare.tag_data = null;
        }
        try self.setAttribute("src", src);
        document.notifyMutation(self, .style);
    }

    /// Loads an inline `data:` URL (such as an embedded SVG widget icon)
    /// synchronously without requiring a `std.Io` handle.
    pub fn setDataUrlSrc(self: *Node, src: []const u8) !void {
        if (self.bits.kind != .element) return error.NotElement;
        if (self.elementBits().tag != .img) return error.NotImage;
        const document = self.ownerDocument();
        const key = document.images.keyFor(src) catch null;
        if (key) |resolved| {
            const rare = try self.ensureRare();
            const copy = try document.allocator.dupe(u8, resolved);
            if (rare.tag_data) |existing| {
                if (existing == .image_key) document.allocator.free(existing.image_key);
            }
            rare.tag_data = .{ .image_key = copy };
            _ = document.images.requestDataUrl(src);
        } else if (self.rareData()) |rare| {
            if (rare.tag_data) |existing| {
                if (existing == .image_key) document.allocator.free(existing.image_key);
            }
            rare.tag_data = null;
        }
        try self.setAttribute("src", src);
        document.notifyMutation(self, .style);
    }

    /// Publishes or clears an `img` element's replaced content. `null` and an
    /// invalid image fall back to the `alt` text. Other tags keep the payload
    /// but never render it. The mutation rebuilds the derived boxes, because
    /// replaced content changes the element's intrinsic size.
    pub fn setImage(self: *Node, image: ?Image) !void {
        if (self.bits.kind == .element) {
            if (image == null) {
                if (self.rareData()) |rare| rare.image = null;
            } else {
                (try self.ensureRare()).image = image;
            }
        }
        self.ownerDocument().notifyMutation(self, .style);
    }

    /// The element's usable replaced image, or null for a text node, for an
    /// `img` without a payload, and for a payload that cannot be painted.
    pub fn imageContent(self: *const Node) ?Image {
        if (self.bits.kind != .element) return null;
        const rare = self.rareData() orelse return null;
        const image = rare.image orelse return null;
        if (!image.valid()) return null;
        return image;
    }

    /// The `alt` text an `img` paints when it has no usable image.
    pub fn altText(self: *const Node) []const u8 {
        return self.getAttribute("alt") orelse "";
    }

    fn spinnerStatePtr(self: *Node) ?*spinner_mod.State {
        if (!self.isTag(.spinner)) return null;
        const rare = self.rareData() orelse return null;
        if (rare.tag_data) |*data| {
            if (data.* == .spinner) return &data.spinner;
        }
        return null;
    }

    pub fn spinnerStateConst(self: *const Node) ?*const spinner_mod.State {
        if (!self.isTag(.spinner)) return null;
        const rare = self.rareData() orelse return null;
        if (rare.tag_data) |*data| {
            if (data.* == .spinner) return &data.spinner;
        }
        return null;
    }

    fn ensureSpinnerState(self: *Node) !*spinner_mod.State {
        const rare = try self.ensureRare();
        if (rare.tag_data == null or rare.tag_data.? != .spinner) {
            rare.tag_data = .{ .spinner = .{} };
        }
        return &rare.tag_data.?.spinner;
    }

    pub fn isSpinner(self: *const Node) bool {
        return self.isTag(.spinner);
    }

    /// Toggles the hidden activity animation. Only `<spinner>` elements keep
    /// spinner state; detached animating spinners pause until reattached.
    pub fn setAnimate(self: *Node, animate: bool) !void {
        if (!self.isTag(.spinner)) return error.NotSpinner;
        const doc = self.ownerDocument();
        const state = try self.ensureSpinnerState();
        if (state.animate == animate) return;
        if (animate) {
            try doc.spinner_nodes.append(doc.allocator, self);
            state.animate = true;
        } else {
            _ = doc.removeSpinnerNodeQuiet(self);
            state.animate = false;
            state.frame = 0;
        }
        doc.notifySpinnerChanged();
    }

    pub fn isAnimated(self: *const Node) bool {
        const state = self.spinnerStateConst() orelse return false;
        return state.animate;
    }

    pub fn setSpinnerVariant(self: *Node, variant: spinner_mod.SpinnerVariant) !void {
        if (!self.isTag(.spinner)) return error.NotSpinner;
        const state = try self.ensureSpinnerState();
        if (state.variant == variant) return;
        state.variant = variant;
        state.frame = 0;
        self.ownerDocument().notifySpinnerChanged();
    }

    pub fn spinnerVariant(self: *const Node) spinner_mod.SpinnerVariant {
        const state = self.spinnerStateConst() orelse return .braille;
        return state.variant;
    }

    pub fn spinnerGlyph(self: *const Node) []const u8 {
        const state = self.spinnerStateConst();
        if (state) |value| return spinner_mod.frameGlyph(value.variant, value.frame);
        return spinner_mod.frameGlyph(.braille, 0);
    }

    fn checkboxState(self: *const Node) ?*CheckboxState {
        const rare = self.rareData() orelse return null;
        if (rare.tag_data) |*data| {
            return if (data.* == .checkbox) &data.checkbox else null;
        }
        return null;
    }

    pub inline fn isCheckbox(self: *const Node) bool {
        return self.isTag(.input) and self.checkboxState() != null;
    }

    pub fn isChecked(self: *const Node) bool {
        if (!self.isElement()) return false;
        const checkbox = self.checkboxState() orelse return false;
        return checkbox.checked orelse (self.getAttribute("checked") != null);
    }

    /// A property write updates the artwork without sending input or change.
    pub fn setChecked(self: *Node, checked: bool) void {
        self.checkboxState().?.checked = checked;
        self.updateCheckboxGlyph();
    }

    pub fn isIndeterminate(self: *const Node) bool {
        if (!self.isElement()) return false;
        const checkbox = self.checkboxState() orelse return false;
        return checkbox.indeterminate;
    }

    /// Sets the third (mixed/indeterminate) visual state without changing
    /// `isChecked()`, matching HTML `HTMLInputElement.indeterminate`.
    pub fn setIndeterminate(self: *Node, indeterminate: bool) void {
        self.checkboxState().?.indeterminate = indeterminate;
        self.updateCheckboxGlyph();
    }

    pub fn setCheckboxGlyphs(self: *Node, glyphs: CheckboxGlyphs) !void {
        // A retained text child can outlive the control that supplied its glyphs.
        const arena = self.ownerDocument().arena.allocator();
        self.checkboxState().?.glyphs = .{
            .checked = try arena.dupe(u8, glyphs.checked),
            .unchecked = try arena.dupe(u8, glyphs.unchecked),
            .indeterminate = try arena.dupe(u8, glyphs.indeterminate),
        };
        self.updateCheckboxGlyph();
    }

    fn updateCheckboxGlyph(self: *Node) void {
        const checkbox = self.checkboxState() orelse return;
        const text_node = self.firstChild() orelse return;
        if (text_node.bits.kind != .text) return;
        const doc = self.ownerDocument();
        const text = text_node.asText();
        doc.releaseTextStorage(text_node, text);
        const glyph = if (checkbox.indeterminate)
            checkbox.glyphs.indeterminate
        else if (self.isChecked())
            checkbox.glyphs.checked
        else
            checkbox.glyphs.unchecked;
        text.storage_data = .{ .slice = .{ .ptr = glyph.ptr, .len = glyph.len } };
        doc.notifyMutation(text_node, .text);
    }

    fn clearCheckbox(self: *Node) void {
        if (self.checkboxState() != null) {
            self.clearChildren();
            if (self.rareData()) |rare| rare.tag_data = null;
            self.setFocusable(false);
        }
    }

    pub fn isSelect(self: *const Node) bool {
        return self.bits.kind == .element and self.elementBits().tag == .select;
    }

    pub fn isOption(self: *const Node) bool {
        return self.bits.kind == .element and self.elementBits().tag == .option;
    }

    /// The select's option elements in tree order. The HTML options collection
    /// includes option descendants; this DOM has no `optgroup`, so option
    /// children are the list.
    pub fn selectOptions(self: *const Node) OptionIterator {
        return .{ .next_node = if (self.isSelect()) self.firstChild() else null };
    }

    pub fn selectOptionCount(self: *const Node) usize {
        var count: usize = 0;
        var options = self.selectOptions();
        while (options.next() != null) count += 1;
        return count;
    }

    pub fn selectOptionAt(self: *const Node, index: usize) ?*Node {
        var options = self.selectOptions();
        var current: usize = 0;
        while (options.next()) |option| : (current += 1) {
            if (current == index) return option;
        }
        return null;
    }

    /// The index of the first selected option, or null when none is selected
    /// (the DOM's `selectedIndex === -1`). Reads the select's option list.
    pub fn selectedIndex(self: *const Node) ?usize {
        var options = self.selectOptions();
        var index: usize = 0;
        while (options.next()) |option| : (index += 1) {
            if (option.isOptionSelected()) return index;
        }
        return null;
    }

    pub fn selectedOption(self: *const Node) ?*Node {
        var options = self.selectOptions();
        while (options.next()) |option| {
            if (option.isOptionSelected()) return option;
        }
        return null;
    }

    /// Selects the option at `index` and deselects every other option, like
    /// the DOM `selectedIndex` setter (also on a multiple select). Null or an
    /// out-of-range index clears the selection. Programmatic selection does
    /// not fire `input`/`change`; only a user action does.
    pub fn setSelectedIndex(self: *Node, index: ?usize) void {
        if (!self.isSelect()) return;
        const target = if (index) |value| self.selectOptionAt(value) else null;
        var changed = false;
        var options = self.selectOptions();
        while (options.next()) |option| {
            const selected = option == target;
            if (option.isSelected() == selected) continue;
            option.setSelected(selected);
            changed = true;
        }
        if (changed) self.ownerDocument().notifyMutation(self, .style);
    }

    /// The value of the first selected option, or "" when nothing is selected.
    pub fn selectValue(self: *const Node) []const u8 {
        const option = self.selectedOption() orelse return "";
        return option.optionValue();
    }

    /// Selects the first option whose value equals `value`. Returns whether a
    /// matching option was found.
    pub fn setSelectValue(self: *Node, value: []const u8) bool {
        var options = self.selectOptions();
        var index: usize = 0;
        while (options.next()) |option| : (index += 1) {
            if (std.mem.eql(u8, option.optionValue(), value)) {
                self.setSelectedIndex(index);
                return true;
            }
        }
        return false;
    }

    /// Whether the `multiple` attribute is present.
    pub fn isMultiple(self: *const Node) bool {
        return self.isSelect() and self.getAttribute("multiple") != null;
    }

    pub fn setMultiple(self: *Node, multiple: bool) !void {
        if (!self.isSelect()) return;
        if (multiple) {
            try self.setAttribute("multiple", "");
        } else {
            self.removeAttribute("multiple");
        }
    }

    /// The `size` attribute as a positive display size. An absent, invalid or
    /// zero attribute means one visible row, the HTML initial value.
    pub fn selectSize(self: *const Node) usize {
        const value = self.getAttribute("size") orelse return 1;
        const parsed = std.fmt.parseInt(usize, value, 10) catch return 1;
        return @max(parsed, 1);
    }

    /// Whether this element is a select that shows one row and allows one
    /// selected option, i.e. the drop-down form.
    fn isSingleSelect(self: *const Node) bool {
        return self.isSelect() and !self.isMultiple() and self.selectSize() <= 1;
    }

    /// The option's index in its parent select, or null when it is not an
    /// option child of a select.
    pub fn optionIndex(self: *const Node) ?usize {
        const parent = self.parent orelse return null;
        if (!parent.isSelect()) return null;
        var options = parent.selectOptions();
        var index: usize = 0;
        while (options.next()) |option| : (index += 1) {
            if (option == self) return index;
        }
        return null;
    }

    /// The option's text: its first text child. A terminal option holds one
    /// label; nested inline markup is not part of the option model.
    pub fn optionText(self: *const Node) []const u8 {
        if (!self.isOption()) return "";
        var child = self.firstChild();
        while (child) |node| : (child = node.next) {
            switch (node.bits.kind) {
                .text => return node.textData(),
                .element => {},
            }
        }
        return "";
    }

    /// The DOM `option.value`: the `value` attribute when present, otherwise
    /// the option's text.
    pub fn optionValue(self: *const Node) []const u8 {
        if (!self.isOption()) return "";
        return self.getAttribute("value") orelse self.optionText();
    }

    /// The DOM `option.label`: the `label` attribute when present, otherwise
    /// the option's text.
    pub fn optionLabel(self: *const Node) []const u8 {
        if (!self.isOption()) return "";
        return self.getAttribute("label") orelse self.optionText();
    }

    pub fn isOptionSelected(self: *const Node) bool {
        if (self.bits.kind != .element) return false;
        const eb = self.elementBits();
        return eb.tag == .option and eb.selected;
    }

    /// Sets the option's selectedness. Selecting an option in a single-select
    /// deselects its siblings; deselecting one leaves the rest untouched, as
    /// assigning to the DOM `selected` property does. No events are fired.
    pub fn setOptionSelected(self: *Node, selected: bool) void {
        if (!self.isOption()) return;
        if (!self.applyOptionSelected(selected)) return;
        self.ownerDocument().notifyMutation(self, .style);
    }

    fn applyOptionSelected(self: *Node, selected: bool) bool {
        if (!self.isOption()) return false;
        var changed = false;
        if (self.isSelected() != selected) {
            self.setSelected(selected);
            changed = true;
        }
        if (selected) {
            if (self.parent) |parent| {
                if (parent.isSingleSelect() and parent.clearSelectedExcept(self)) changed = true;
            }
        }
        return changed;
    }

    fn clearSelectedExcept(self: *Node, keep: *Node) bool {
        var changed = false;
        var options = self.selectOptions();
        while (options.next()) |option| {
            if (option == keep) continue;
            if (!option.isSelected()) continue;
            option.setSelected(false);
            changed = true;
        }
        return changed;
    }

    /// HTML's "ask for a reset" for a single-select: when no option is
    /// selected, select the first enabled option. Returns whether it changed
    /// the selection.
    fn resetSelectSelection(self: *Node) bool {
        if (!self.isSingleSelect()) return false;
        if (self.selectedIndex() != null) return false;
        var options = self.selectOptions();
        while (options.next()) |option| {
            if (option.isDisabled()) continue;
            option.setSelected(true);
            self.ownerDocument().notifyMutation(self, .style);
            return true;
        }
        return false;
    }

    /// Whether the `disabled` attribute is present. Applies to controls such
    /// as `select` and `option`.
    pub fn isDisabled(self: *const Node) bool {
        return self.getAttribute("disabled") != null;
    }

    pub fn setDisabled(self: *Node, disabled: bool) !void {
        if (self.bits.kind != .element) return;
        if (disabled) {
            try self.setAttribute("disabled", "");
        } else {
            self.removeAttribute("disabled");
        }
    }

    /// The paint style that applies to this text node. Elements return null;
    /// their paint flow is merged from the element's style by the painter.
    pub fn paintStyle(self: *const Node) ?*const style_mod.PaintStyle {
        return switch (self.bits.kind) {
            .text => self.asTextConst().paint_ref orelse &empty_paint_style,
            .element => null,
        };
    }

    /// The flow overrides carried by a text node.
    pub fn textFlow(self: *const Node) style_mod.TextFlow {
        return switch (self.bits.kind) {
            .text => blk: {
                const tb = self.textBits();
                break :blk .{
                    .white_space = if (tb.white_space == 0) null else @fromBackingInt(@intCast(tb.white_space - 1)),
                    .word_break = if (tb.word_break == 0) null else @fromBackingInt(@intCast(tb.word_break - 1)),
                    .overflow_wrap = if (tb.overflow_wrap == 0) null else @fromBackingInt(@intCast(tb.overflow_wrap - 1)),
                };
            },
            .element => .{},
        };
    }

    /// Element style. Text nodes carry paint/flow only; use `paintStyle`.
    pub fn style(self: *const Node) Style {
        const eb = self.elementBits();
        const element = self.asElementConst();
        return switch (eb.style_storage) {
            .none => empty_style,
            .inline_paint => element.payload.inline_paint.toStyle(),
            .pooled_paint => @as(*const style_mod.CompactPaint, @ptrCast(@alignCast(element.payload.normal.style_ptr.?))).toStyle(),
            .full_style => @as(*const style_mod.StoredStyle, @ptrCast(@alignCast(element.payload.normal.style_ptr.?))).toStyle(),
        };
    }

    /// DOM Node.contains includes the node itself, even in a detached tree.
    pub fn contains(self: *const Node, other: ?*const Node) bool {
        return isAncestorOf(self, other orelse return false);
    }

    pub inline fn firstChild(self: *const Node) ?*Node {
        if (self.bits.kind != .element) return null;
        return self.asElementConst().first_child;
    }

    pub fn lastChild(self: *const Node) ?*Node {
        const first = self.firstChild() orelse return null;
        return first.prev;
    }

    pub fn nextSibling(self: *const Node) ?*Node {
        return self.next;
    }

    pub fn previousSibling(self: *const Node) ?*Node {
        const parent = self.parent orelse return null;
        if (parent.firstChild() == self) return null;
        return self.prev;
    }

    pub fn appendChild(self: *Node, child: *Node) !*Node {
        const doc = self.ownerDocument();
        if (child.ownerDocument() != doc) return error.WrongDocument;
        if (child == self or (child.firstChild() != null and isAncestorOf(child, self))) return error.Cycle;
        self.detachForMove(child);
        child.bits.awaiting_insertion = false;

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
        if (child.bits.is_hovered) Document.setHoverChain(self, true);
        doc.didInsertNode(child);
        doc.notifyMutation(child, .tree);
        doc.notifySpinnerTreeChanged();
        return child;
    }

    pub fn insertBefore(self: *Node, child: *Node, reference: ?*Node) !*Node {
        const ref = reference orelse return self.appendChild(child);
        if (ref.parent != self) return error.NotFound;
        const doc = self.ownerDocument();
        if (child.ownerDocument() != doc) return error.WrongDocument;
        if (child == self or (child.firstChild() != null and isAncestorOf(child, self))) return error.Cycle;
        if (child == ref) return child;
        self.detachForMove(child);
        child.bits.awaiting_insertion = false;

        const elem = self.asElement();
        child.parent = self;
        child.next = ref;
        child.prev = ref.prev;
        if (elem.first_child == ref) {
            elem.first_child = child;
        } else {
            ref.prev.?.next = child;
        }
        ref.prev = child;
        if (child.bits.is_hovered) Document.setHoverChain(self, true);
        doc.didInsertNode(child);
        doc.notifyMutation(child, .tree);
        doc.notifySpinnerTreeChanged();
        return child;
    }

    /// Returns an owning reference. Balance it with release(), including after reinsertion.
    pub fn removeChild(self: *Node, child: *Node) *Node {
        _ = child.retain();
        return self.detachChild(child, true);
    }

    fn detachForMove(destination: *Node, child: *Node) void {
        const parent = child.parent orelse {
            const child_doc = child.ownerDocument();
            if (child_doc.root == child) {
                child_doc.root = null;
                child_doc.clearDetachedHover();
                event.clearDetachedFocus(child_doc);
            }
            return;
        };
        const doc = parent.ownerDocument();
        const stays_connected = if (doc.root) |root| isAncestorOf(root, destination) else false;
        _ = parent.detachChild(child, !stays_connected);
    }

    fn detachChild(self: *Node, child: *Node, clear_focus: bool) *Node {
        std.debug.assert(child.parent == self);
        const doc = self.ownerDocument();
        // Focus does not survive leaving the tree, and no blur fires for an
        // element that is already gone (Lightpanda and TermDOM both do this).
        if (clear_focus) {
            event.clearFocusWithin(doc, child);
            doc.text_selection.detach(child);
            if (doc.pointer_capture) |target| {
                if (isAncestorOf(child, target)) doc.pointer_capture = null;
            }
        }
        // Hover follows the pointer when a node leaves its parent.
        doc.clearHoverWithin(child);
        const elem = self.asElement();
        const first = elem.first_child.?;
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
        doc.didRemoveNode(child, self);
        doc.notifyMutation(child, .tree);
        doc.notifySpinnerTreeChanged();
        return child;
    }

    pub fn remove(self: *Node) void {
        if (self.parent) |parent| {
            _ = parent.detachChild(self, true);
        } else {
            const doc = self.ownerDocument();
            if (doc.root == self) {
                doc.root = null;
                doc.clearDetachedHover();
                event.clearDetachedFocus(doc);
                doc.notifyMutation(self, .tree);
                doc.notifySpinnerTreeChanged();
            }
        }
        self.bits.awaiting_insertion = false;
        self.collectIfUnowned();
    }

    /// Drops the ownership of each child. Independently retained subtrees survive.
    pub fn clearChildren(self: *Node) void {
        if (self.bits.kind != .element) return;
        const doc = self.ownerDocument();
        if (self.bits.is_hovered and doc.hover_target != self) {
            _ = doc.setHoverTarget(null);
        }
        const elem = self.asElement();
        if (elem.first_child == null) return;
        if (doc.text_selection.scope) |scope| {
            if (scope != self and isAncestorOf(self, scope)) doc.text_selection.clear();
        }
        if (doc.active_element) |node| if (node != self and isAncestorOf(self, node)) {
            doc.clearTextCursor(node);
            doc.active_element = null;
        };
        if (doc.focus_start) |node| if (node != self and isAncestorOf(self, node)) {
            doc.focus_start = null;
        };
        var child = elem.first_child;
        elem.first_child = null;
        while (child) |current| {
            child = current.next;
            current.parent = null;
            current.next = null;
            current.prev = null;
            current.collectIfUnowned();
        }
        doc.notifyMutation(self, .tree);
        doc.notifySpinnerTreeChanged();
    }

    pub fn appendText(self: *Node, data: []const u8) !*Node {
        const child = try self.ownerDocument().createText(data);
        errdefer child.remove();
        return self.appendChild(child);
    }

    pub fn setTextContent(self: *Node, data: []const u8) !void {
        const doc = self.ownerDocument();
        switch (self.bits.kind) {
            .text => {
                try self.setTextOwned(data);
                doc.notifyMutation(self, .text);
            },
            .element => {
                // The input slice can belong to one of the children being replaced.
                const replacement = if (data.len != 0) try doc.createText(data) else null;
                errdefer if (replacement) |node| node.remove();
                self.clearChildren();
                if (replacement) |node| _ = try self.appendChild(node);
                doc.notifyMutation(self, .tree);
            },
        }
    }

    pub fn textContentAlloc(self: *Node, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try appendTextContent(self, allocator, &out);
        return out.toOwnedSlice(allocator);
    }

    fn appendTextContent(node: *Node, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        switch (node.bits.kind) {
            .text => try out.appendSlice(allocator, node.textData()),
            .element => {
                var child = node.firstChild();
                while (child) |current| : (child = current.next) {
                    try appendTextContent(current, allocator, out);
                }
            },
        }
    }

    pub fn setAttribute(self: *Node, name: []const u8, value: []const u8) !void {
        if (self.bits.kind != .element) return;
        const doc = self.ownerDocument();
        try self.writeAttributeValue(name, value);
        const element_tag = self.elementBits().tag;
        if (element_tag == .input) {
            if (std.mem.eql(u8, name, "type")) {
                if (std.ascii.eqlIgnoreCase(value, "checkbox")) {
                    if (self.checkboxState() == null) {
                        try self.setTextContent("☐");
                        self.rareData().?.tag_data = .{ .checkbox = .{} };
                        self.setFocusable(true);
                        self.updateCheckboxGlyph();
                    }
                } else self.clearCheckbox();
            } else if (std.mem.eql(u8, name, "checked")) self.updateCheckboxGlyph();
        }
        // The selected content attribute is the option's default selectedness.
        // A browser applies the selectedness setting algorithm when it changes.
        if (element_tag == .option and std.mem.eql(u8, name, "selected")) {
            _ = self.applyOptionSelected(true);
        }
        doc.notifyMutation(self, .style);
    }

    pub fn getAttribute(self: *const Node, name: []const u8) ?[]const u8 {
        if (self.bits.kind != .element) return null;
        const rare = self.rareData() orelse return null;
        for (rare.attributes.items) |attr| {
            if (std.mem.eql(u8, attr.name, name)) return attr.value;
        }
        return null;
    }

    pub fn hasAttribute(self: *const Node, name: []const u8) bool {
        return self.getAttribute(name) != null;
    }

    pub fn getTestId(self: *const Node) ?[]const u8 {
        if (!self.ownerDocument().test_ids_enabled) return null;
        return self.getAttribute(test_id_attribute);
    }

    /// Sets or clears the node's `data-testid` attribute. Disabled documents
    /// and non-elements are no-ops before any allocation. Test ids are
    /// non-visual, so an update does not notify a style/layout mutation.
    pub fn setTestId(self: *Node, id: ?[]const u8) !void {
        if (self.bits.kind != .element) return;
        const doc = self.ownerDocument();
        if (!doc.test_ids_enabled) return;
        const existing = self.getAttribute(test_id_attribute);
        if (id) |value| {
            if (existing) |current| if (std.mem.eql(u8, current, value)) return;
            try self.writeAttributeValue(test_id_attribute, value);
        } else {
            if (existing == null) return;
            _ = self.removeAttributeValue(test_id_attribute);
        }
    }

    /// Writes or replaces one attribute value without DOM-specific side
    /// effects or mutation notification. Shared by `setAttribute` and
    /// `setTestId`.
    fn writeAttributeValue(self: *Node, name: []const u8, value: []const u8) !void {
        const doc = self.ownerDocument();
        const rare = try self.ensureRare();
        for (rare.attributes.items) |*attr| {
            if (std.mem.eql(u8, attr.name, name)) {
                const val = try doc.allocator.dupe(u8, value);
                doc.allocator.free(attr.value);
                attr.value = val;
                return;
            }
        }
        try rare.attributes.ensureUnusedCapacity(doc.allocator, 1);
        const key = try doc.allocator.dupe(u8, name);
        errdefer doc.allocator.free(key);
        const val = try doc.allocator.dupe(u8, value);
        rare.attributes.appendAssumeCapacity(.{ .name = key, .value = val });
    }

    fn removeAttributeValue(self: *Node, name: []const u8) bool {
        if (self.bits.kind != .element) return false;
        const rare = self.rareData() orelse return false;
        const alloc = self.ownerDocument().allocator;
        for (rare.attributes.items, 0..) |attr, i| {
            if (std.mem.eql(u8, attr.name, name)) {
                alloc.free(attr.name);
                alloc.free(attr.value);
                _ = rare.attributes.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    pub fn removeAttribute(self: *Node, name: []const u8) void {
        const doc = self.ownerDocument();
        _ = self.removeAttributeValue(name);
        if (self.isCheckbox()) {
            if (std.mem.eql(u8, name, "type")) self.clearCheckbox() else if (std.mem.eql(u8, name, "checked")) self.updateCheckboxGlyph();
        }
        doc.notifyMutation(self, .style);
    }

    /// A paint-only decoration follows this box through layout and clipping.
    pub fn setDecoration(self: *Node, value: ?Decoration) !void {
        if (value == null and !self.hasRareData()) return;
        (try self.ensureRare()).decoration = value;
    }

    pub fn setPointerEvents(self: *Node, enabled: bool) void {
        if (self.bits.kind != .element) return;
        var eb = self.elementBits();
        if (eb.pointer_events == enabled) return;
        eb.pointer_events = enabled;
        self.setElementBits(eb);
        if (self.ownerDocument().observer) |observer| {
            if (observer.on_hit_test_invalidated) |cb| cb(observer.context);
        }
    }

    pub fn classList(self: *const Node) []const u16 {
        return switch (self.bits.kind) {
            .element => blk: {
                const len = self.elementBits().class_len;
                if (len == 0) break :blk &.{};
                if (len == class_len_spilled) {
                    break :blk self.rareData().?.extra_classes.items;
                }
                break :blk self.asElementConst().payload.normal.inline_classes[0..len];
            },
            .text => &.{},
        };
    }

    /// Replaces the element's class list. Class names are enum values (or
    /// plain integers) indexing the document's stylesheet.
    pub fn setClasses(self: *Node, classes: anytype) !void {
        if (self.bits.kind != .element) return;
        var eb = self.elementBits();
        if (eb.class_len == class_len_spilled) {
            self.rareData().?.extra_classes.clearRetainingCapacity();
        }
        eb.class_len = 0;
        self.setElementBits(eb);
        if (comptime isTuplePointer(@TypeOf(classes))) {
            inline for (classes.*) |class| try self.appendClassId(class);
        } else {
            for (classes) |class| try self.appendClassId(class);
        }
        self.ownerDocument().notifyMutation(self, .style);
    }

    pub fn addClass(self: *Node, class: anytype) !void {
        if (self.bits.kind != .element) return;
        const id = css.classId(class);
        if (hasClassId(self.classList(), id)) return;
        try self.appendClassId(id);
        self.ownerDocument().notifyMutation(self, .style);
    }

    pub fn hasClass(self: *const Node, class: anytype) bool {
        if (self.bits.kind != .element) return false;
        return hasClassId(self.classList(), css.classId(class));
    }

    pub fn removeClass(self: *Node, class: anytype) void {
        if (self.bits.kind != .element) return;
        const id = css.classId(class);
        const element = self.asElement();
        var eb = self.elementBits();
        if (eb.class_len == 0) {
            self.ownerDocument().notifyMutation(self, .style);
            return;
        }
        if (eb.class_len != class_len_spilled) {
            var i: usize = 0;
            while (i < eb.class_len) {
                if (element.payload.normal.inline_classes[i] == id) {
                    var j = i;
                    while (j + 1 < eb.class_len) : (j += 1) {
                        element.payload.normal.inline_classes[j] = element.payload.normal.inline_classes[j + 1];
                    }
                    eb.class_len -= 1;
                } else {
                    i += 1;
                }
            }
            self.setElementBits(eb);
        } else {
            const extra = &self.rareData().?.extra_classes;
            var i: usize = 0;
            while (i < extra.items.len) {
                if (extra.items[i] == id) {
                    _ = extra.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
            if (extra.items.len <= element.payload.normal.inline_classes.len) {
                @memcpy(element.payload.normal.inline_classes[0..extra.items.len], extra.items);
                eb.class_len = @intCast(extra.items.len);
                self.setElementBits(eb);
                extra.clearRetainingCapacity();
            }
        }
        self.ownerDocument().notifyMutation(self, .style);
    }

    pub fn toggleClass(self: *Node, class: anytype) !void {
        const id = css.classId(class);
        if (self.hasClass(id)) {
            self.removeClass(id);
        } else {
            try self.addClass(id);
        }
    }

    fn spillInlinePaintForClasses(self: *Node, doc: *Document, element: *Element, eb: *ElementBits) !void {
        if (eb.style_storage != .inline_paint) return;
        const saved = element.payload.inline_paint;
        const ptr = try doc.paint_decl_pool.create(doc.allocator);
        ptr.* = saved;
        element.payload = .{ .normal = .{ .style_ptr = ptr, .inline_classes = undefined } };
        eb.style_storage = .pooled_paint;
        self.setElementBits(eb.*);
    }

    fn appendClassId(self: *Node, class: anytype) !void {
        const id = css.classId(class);
        if (hasClassId(self.classList(), id)) return;
        const element = self.asElement();
        var eb = self.elementBits();
        const doc = self.ownerDocument();
        if (eb.style_storage == .inline_paint) {
            try self.spillInlinePaintForClasses(doc, element, &eb);
        }
        if (eb.class_len < element.payload.normal.inline_classes.len) {
            element.payload.normal.inline_classes[eb.class_len] = id;
            eb.class_len += 1;
            self.setElementBits(eb);
            return;
        }
        if (eb.class_len != class_len_spilled) {
            const rare = try self.ensureRare();
            try rare.extra_classes.ensureTotalCapacity(doc.allocator, element.payload.normal.inline_classes.len + 1);
            rare.extra_classes.appendSliceAssumeCapacity(element.payload.normal.inline_classes[0..eb.class_len]);
            rare.extra_classes.appendAssumeCapacity(id);
            eb.class_len = class_len_spilled;
            self.setElementBits(eb);
            return;
        }
        try self.rareData().?.extra_classes.append(doc.allocator, id);
    }
};

fn isTuplePointer(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            if (pointer.size != .one) return false;
            switch (@typeInfo(pointer.child)) {
                .@"struct" => |inner| return inner.is_tuple,
                else => return false,
            }
        },
        else => return false,
    }
}

fn hasClassId(items: []const u16, id: u16) bool {
    for (items) |item| {
        if (item == id) return true;
    }
    return false;
}

/// HTML-ish initial display for the small tag set. `img` and the built-in
/// `spinner` replaced element participate in the inline flow as atomic items.
/// `select` is an inline-block form control. `option` elements are not in the
/// page's flow: a browser renders them in the select's dropdown, so this DOM
/// keeps them out of layout and a widget renders the list.
pub fn defaultDisplay(tag: Tag) style_mod.Display {
    return switch (tag) {
        .div, .generic, .footer, .ul, .ol, .p, .h1, .h2, .h3, .h4, .h5, .h6, .blockquote, .hr, .pre, .dl, .dt, .dd, .details, .summary, .caption => .block,
        .table => .table,
        .thead, .tbody, .tfoot => .table_row_group,
        .tr => .table_row,
        .th, .td => .table_cell,
        .li => .list_item,
        .span, .img, .spinner, .a, .strong, .em, .del, .u, .mark, .small, .sup, .sub, .code, .kbd, .q, .br => .inline_,
        .button, .input, .select => .inline_block,
        .option => .none,
    };
}

pub const ChildIterator = struct {
    next_node: ?*Node,

    pub fn next(self: *ChildIterator) ?*Node {
        const node = self.next_node orelse return null;
        self.next_node = node.next;
        return node;
    }
};

pub fn children(node: *const Node) ChildIterator {
    return .{ .next_node = node.firstChild() };
}

/// Iterates a select's option children in tree order, skipping text and other
/// element children.
pub const OptionIterator = struct {
    next_node: ?*Node,

    pub fn next(self: *OptionIterator) ?*Node {
        var current = self.next_node;
        while (current) |node| {
            self.next_node = node.next;
            if (node.isOption()) return node;
            current = node.next;
        }
        return null;
    }
};

fn isAncestorOf(ancestor: *const Node, node: *const Node) bool {
    var current: ?*const Node = node;
    while (current) |n| {
        if (n == ancestor) return true;
        current = n.parent;
    }
    return false;
}

/// Terminal display width of one codepoint in isolation.
///
/// This follows the reference `wcwidth` policy: East Asian Wide/Fullwidth scalars are
/// two cells, ambiguous scalars are narrow, combining and format scalars are
/// zero, and everything printable is one. Text is measured through
/// `ui.text.width`, which also folds combining marks and multi-codepoint emoji
/// into their grapheme cluster.
pub fn defaultMeasureWidth(cp: u21) u2 {
    return text_width.codepoint(cp);
}

const Decoded = struct { cp: u21, len: usize };

pub fn decodeAt(text: []const u8, offset: usize) Decoded {
    if (offset >= text.len) return .{ .cp = 0, .len = 0 };
    const byte = text[offset];
    if (byte < 0x80) return .{ .cp = byte, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(byte) catch return .{ .cp = byte, .len = 1 };
    if (offset + len > text.len) return .{ .cp = byte, .len = 1 };
    const cp = std.unicode.utf8Decode(text[offset .. offset + len]) catch return .{ .cp = byte, .len = 1 };
    return .{ .cp = cp, .len = len };
}

pub fn nextTabStop(column: usize, tab_size: usize) usize {
    const size = @max(tab_size, 1);
    return column + size - column % size;
}
