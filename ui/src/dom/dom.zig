//! A small DOM-like retained tree for the terminal UI.
//!
//! The link layout follows Lightpanda's Zig DOM (see docs/terminal-ui.md):
//! `first_child.?.prev` is the last child, so `lastChild` and `nextSibling` are
//! O(1); detached nodes have null links. Lightpanda uses a contiguous
//! prototype chain because it needs JS/WebIDL interop. We do not, so the node
//! payload is a tagged union instead.
//!
//! Nodes are owned by their tree, by detached builders, and by explicit
//! retain/release pairs. The document is the lifetime boundary on reset.
//!
//! `img` is the only replaced element. `Node.setImage` publishes already
//! resolved content; `Node.setSrc(uri, io)` is the browser path: the document's
//! image store (`ui/src/image/loader.zig`) resolves, reads, fetches and decodes
//! the source off the window thread and the element paints kitty placeholder
//! cells once it is ready. Without content the element paints its `alt`
//! attribute, the way a browser falls back to alt text.

const std = @import("std");
const css = @import("../style/css.zig");
const event = @import("event.zig");
const image_loader = @import("../image/loader.zig");
const kitty = @import("../terminal/image.zig");
const style_mod = @import("../style/style.zig");
const text_width = @import("../text_width.zig");

pub const Style = style_mod.Style;
pub const HoverStyle = style_mod.HoverStyle;
pub const Rect = style_mod.Rect;
pub const Key = event.Key;
pub const KeyEvent = event.KeyEvent;
pub const MouseButton = event.MouseButton;
pub const MouseEvent = event.MouseEvent;
pub const MouseKind = event.MouseKind;
pub const Modifiers = event.Modifiers;
pub const FocusEvent = event.FocusEvent;
pub const Listener = event.Listener;
pub const FocusDirection = event.FocusDirection;
pub const UiEvent = event.UiEvent;
pub const UiEventKind = event.UiEventKind;

pub const Tag = enum { div, span, generic, footer, img, button, input, select, option };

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

pub const Text = struct {
    data: []const u8,
    /// Paint properties carried by the text run (the CSS-class analogue). The
    /// editor's class cache sets `paint_ref` to share one object across runs.
    paint: style_mod.PaintStyle = .{},
    paint_ref: ?*const style_mod.PaintStyle = null,
    /// Text-flow overrides extracted from the last `setStyle`.
    flow: style_mod.TextFlow = .{},
    rect: Rect = .{},
};

pub const CheckboxGlyphs = struct {
    checked: []const u8 = "☑",
    unchecked: []const u8 = "☐",
};

const CheckboxState = struct {
    // Null follows the checked content attribute until the live property is set.
    checked: ?bool = null,
    glyphs: CheckboxGlyphs = .{},
};

pub const Element = struct {
    /// Only checkbox inputs and images with a source need this arena-owned data.
    const TagData = union(enum) {
        checkbox: CheckboxState,
        image_key: []const u8,
    };

    tag_data: ?*TagData = null,
    tag: Tag,
    attributes: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Class IDs indexing `Document.class_styles`; order is cascade order.
    classes: std.ArrayListUnmanaged(u16) = .empty,
    /// Authored inline declaration. Class declarations resolve first, then
    /// this declaration wins.
    style: Style = .{},
    /// Replaced content of an `img` element; null renders the `alt` text.
    /// Set it with `Node.setImage`.
    image: ?Image = null,
    /// Selectedness of an `option` element (the DOM `selected` property). The
    /// `selected` attribute is the default selectedness and setting it through
    /// `setAttribute` also sets this field, the way a browser applies the
    /// selectedness setting algorithm. A single-select `select` keeps at most
    /// one option selected; the list lives on the options themselves, so the
    /// select's own `selectedIndex` is derived.
    selected: bool = false,
    /// Paint-only overrides applied while this element is in the hover chain
    /// (the pointer target or one of its ancestors). `null` opts the element
    /// out of hover. Kept separate from `Style` so layout boxes never copy it
    /// and hover cannot invalidate layout. Set it with `Node.setHoverStyle`.
    hover_style: ?HoverStyle = null,
    rect: Rect = .{},
    /// Participates in keyboard focus. Natively focusable tags are not
    /// implicit here; the code that builds the node opts in.
    focusable: bool = false,
    /// Sequential focus order. Positive values are visited first in ascending
    /// order; `0` uses tree order; negative values are focusable but skipped
    /// by Tab, as in HTML.
    tab_index: i32 = 0,
    /// CSS `pointer-events` analogue: a transparent container that lays out
    /// children but is not itself a hit-test target.
    pointer_events: bool = true,

    fn checkboxState(self: *const Element) ?*CheckboxState {
        const data = self.tag_data orelse return null;
        return if (data.* == .checkbox) &data.checkbox else null;
    }

    pub fn imageKey(self: *const Element) ?[]const u8 {
        const data = self.tag_data orelse return null;
        return if (data.* == .image_key) data.image_key else null;
    }
};

pub const MutationKind = enum { tree, style, text };

/// WebKit-style invalidation: the DOM reports a mutation, and the attached
/// layout context decides which boxes need rebuilding or layout. The document
/// itself stores no layout state.
pub const MutationObserver = struct {
    context: *anyopaque,
    on_mutation: *const fn (context: *anyopaque, node: *Node, kind: MutationKind) void,
    on_reset: ?*const fn (context: *anyopaque) void = null,

    pub fn notify(self: MutationObserver, node: *Node, kind: MutationKind) void {
        self.on_mutation(self.context, node, kind);
    }
};

pub const Document = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    live_nodes: std.ArrayList(*Node) = .empty,
    root: ?*Node = null,
    /// The element that owns keyboard focus. Read it through `activeElement`,
    /// which falls back to the root like a browser's body.
    active_element: ?*Node = null,
    /// The element last hit by pointer motion. `Node.isHovered` derives the
    /// CSS-like hover chain from it. Cleared when the node leaves the tree.
    hover_target: ?*Node = null,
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
    tab_size: usize,
    measure_width: *const fn (u21) u2,
    observer: ?MutationObserver = null,
    /// Array-backed class stylesheet. Class IDs are indices into this table;
    /// `clear()` keeps it (like a webpage's stylesheets), `deinit` frees it.
    class_styles: css.StyleTable = .{},
    /// Decoded document images and their terminal uploads. Created with the
    /// document, survives `clear()` like the stylesheet, and is fed by
    /// `Node.setSrc`.
    images: *image_loader.Store,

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
        cols: usize,
        rows: usize,
        tab_size: usize = 4,
        measure_width: *const fn (u21) u2 = defaultMeasureWidth,
        /// Kitty runtime used to upload `src` images. Without it (or with a
        /// disabled runtime) the elements paint their `alt` text.
        image_runtime: ?*kitty.Runtime = null,
        /// Base path for relative `src` values (the Markdown document's folder).
        image_base_path: []const u8 = "",
    };

    pub fn setObserver(self: *Document, observer: ?MutationObserver) void {
        self.observer = observer;
    }

    pub fn notifyMutation(self: *Document, node: *Node, kind: MutationKind) void {
        if (self.observer) |observer| observer.notify(node, kind);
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
    pub fn classStyle(self: *const Document, id: u16) ?*const Style {
        return self.class_styles.get(id);
    }

    /// Merges class declarations in list order into one declaration.
    pub fn mergedClassStyle(self: *const Document, classes: anytype) Style {
        return css.mergeClasses(&self.class_styles, classes);
    }

    /// The computed style of a node, resolving declarations from the root
    /// down. This walks ancestors and is intended for DOM-side checks and
    /// tests, not for box derivation (which threads the parent computed style).
    pub fn computedStyle(self: *const Document, node: *const Node) style_mod.ComputedStyle {
        const parent_style = if (node.parent) |parent| self.computedStyle(parent) else style_mod.ComputedStyle{};
        return switch (node.kind) {
            .element => |*element| css.resolveElementStylePtr(
                &parent_style,
                &self.class_styles,
                element.classes.items,
                &element.style,
                defaultDisplay(element.tag),
            ),
            .text => parent_style,
        };
    }

    fn invalidateClassStyles(self: *Document) void {
        if (self.root) |root| self.notifyMutation(root, .style);
    }

    pub fn init(allocator: std.mem.Allocator, options: Options) !Document {
        const images = try image_loader.Store.init(allocator, options.image_runtime, options.image_base_path);
        errdefer images.deinit();
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .cols = @max(options.cols, 1),
            .rows = @max(options.rows, 1),
            .tab_size = @max(options.tab_size, 1),
            .measure_width = options.measure_width,
            .images = images,
        };
    }

    pub fn deinit(self: *Document) void {
        self.generation +%= 1;
        self.freeNodes();
        self.live_nodes.deinit(self.allocator);
        self.images.deinit();
        self.class_styles.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Attaches or replaces the kitty runtime used for `src` images. The store
    /// drops previously uploaded images because a different runtime owns a
    /// different id space.
    pub fn setImageRuntime(self: *Document, runtime: ?*kitty.Runtime) void {
        self.images.setRuntime(runtime);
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
        if (self.observer) |observer| if (observer.on_reset) |reset| reset(observer.context);
        self.freeNodes();
        self.paint_styles = .empty;
        _ = self.arena.reset(.retain_capacity);
        self.root = null;
        self.active_element = null;
        self.hover_target = null;
        self.focus_start = null;
        self.generation +%= 1;
    }

    /// Clears the hover target when it lies inside `subtree` (inclusive),
    /// before the subtree is unlinked.
    fn clearHoverWithin(self: *Document, subtree: *Node) void {
        const target = self.hover_target orelse return;
        if (isAncestorOf(subtree, target)) self.hover_target = null;
    }

    /// Clears hover after the root changed, when the target is no longer
    /// connected to the new tree.
    fn clearDetachedHover(self: *Document) void {
        const target = self.hover_target orelse return;
        const root = self.root orelse {
            self.hover_target = null;
            return;
        };
        if (!isAncestorOf(root, target)) self.hover_target = null;
    }

    /// Applies the HTML select reset algorithm for an option that entered a
    /// select: a newly selected option wins over its siblings, and a
    /// single-select that still has no selected option selects its first
    /// enabled option. This is the DOM's own behavior; no widget drives it.
    fn didInsertNode(self: *Document, node: *Node) void {
        _ = self;
        const parent = node.parent orelse return;
        if (!parent.isSelect() or !node.isOption()) return;
        if (node.asElement().selected) {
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
        return self.createNode(.{ .element = .{ .tag = tag } });
    }

    fn createNode(self: *Document, kind: Node.Kind) !*Node {
        const node = try self.allocator.create(Node);
        errdefer self.allocator.destroy(node);
        node.* = .{
            .kind = kind,
            .document = self,
            .storage = std.heap.ArenaAllocator.init(self.allocator),
            .live_index = self.live_nodes.items.len,
        };
        try self.live_nodes.append(self.allocator, node);
        return node;
    }

    fn freeNodes(self: *Document) void {
        for (self.live_nodes.items) |node| {
            node.storage.deinit();
            self.allocator.destroy(node);
        }
        self.live_nodes.clearRetainingCapacity();
    }

    pub fn createText(self: *Document, data: []const u8) !*Node {
        const node = try self.createTextBorrowed("");
        errdefer node.remove();
        node.kind.text.data = try node.storage.allocator().dupe(u8, data);
        return node;
    }

    /// The caller keeps the bytes valid until the text is replaced or released.
    pub fn createTextBorrowed(self: *Document, data: []const u8) !*Node {
        return self.createNode(.{ .text = .{ .data = data } });
    }

    pub fn setRoot(self: *Document, root: *Node) void {
        std.debug.assert(root.document == self);
        const previous = self.root;
        if (root.parent) |parent| _ = parent.detachChild(root, true);
        root.ownership.awaiting_insertion = false;
        self.root = root;
        event.clearDetachedFocus(self);
        self.clearDetachedHover();
        if (previous) |old| if (old != root) old.collectIfUnowned();
        self.notifyMutation(root, .tree);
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
        self.hover_target = target;
        return true;
    }

    /// Clears the pointer target. Returns whether it changed.
    pub fn clearHover(self: *Document) bool {
        return self.setHoverTarget(null);
    }

    /// The focused element, or the root when nothing is focused. Browsers
    /// return the body in the same situation; our root viewport is that
    /// fallback. Use `focusedElement` when "nothing focused" must be distinct.
    pub fn activeElement(self: *const Document) ?*Node {
        return event.activeElement(self);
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
            // libwcwidth parses tab stops and folds combining marks, flags and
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

pub const Node = struct {
    pub const Kind = union(enum) {
        element: Element,
        text: Text,
    };

    kind: Kind,
    storage: std.heap.ArenaAllocator,
    live_index: usize,
    // A successful first insertion adopts the construction reference.
    // Explicit retains survive insertion and removal.
    ownership: packed struct(u32) { refs: u31 = 0, awaiting_insertion: bool = true } = .{},

    parent: ?*Node = null,
    // The first child's `prev` points at the last child.
    first_child: ?*Node = null,
    next: ?*Node = null,
    prev: ?*Node = null,
    document: *Document,
    /// Event listeners in registration order. Removing marks an entry removed
    /// instead of shifting the list, so an in-progress dispatch stays valid.
    /// The backing list shares the lifetime of the node.
    listeners: std.ArrayList(event.ListenerEntry) = .empty,
    /// An independent strong reference, valid until the document resets.
    pub fn retain(self: *Node) *Node {
        self.ownership.refs = std.math.add(u31, self.ownership.refs, 1) catch @panic("DOM node reference count overflow");
        return self;
    }

    /// Balances one successful retain(). The node may be freed by this call.
    pub fn release(self: *Node) void {
        std.debug.assert(self.ownership.refs != 0);
        self.ownership.refs -= 1;
        self.collectIfUnowned();
    }

    fn collectIfUnowned(self: *Node) void {
        const doc = self.document;
        if (self.parent != null or self.ownership.awaiting_insertion or self.ownership.refs != 0 or doc.root == self) return;
        var child = self.first_child;
        while (child) |node| {
            child = node.next;
            node.parent = null;
            node.prev = null;
            node.next = null;
            node.collectIfUnowned();
        }
        if (doc.hover_target == self) doc.hover_target = null;
        if (doc.focus_start == self) doc.focus_start = null;
        if (doc.active_element == self) doc.active_element = null;
        const i = self.live_index;
        _ = doc.live_nodes.swapRemove(i);
        if (i < doc.live_nodes.items.len) doc.live_nodes.items[i].live_index = i;
        self.storage.deinit();
        doc.allocator.destroy(self);
    }

    /// Registers a listener. Adding is O(1) amortized; dispatch walks the list
    /// in registration order.
    pub fn addEventListener(self: *Node, listener: Listener) !void {
        try self.listeners.append(
            self.storage.allocator(),
            .{ .listener = listener },
        );
    }

    /// Removes the first listener equal to `listener`; returns whether one was
    /// found. The entry stays in the list as a tombstone so a dispatch that is
    /// already walking it remains safe and does not invoke it.
    pub fn removeEventListener(self: *Node, listener: Listener) bool {
        for (self.listeners.items) |*entry| {
            if (entry.removed) continue;
            if (entry.listener.eql(listener)) {
                entry.removed = true;
                return true;
            }
        }
        return false;
    }

    /// Makes this node the active element when it is focusable and connected.
    pub fn focus(self: *Node) bool {
        return self.document.focus(self);
    }

    /// Clears focus when this node is the active element.
    pub fn blur(self: *Node) void {
        if (self.document.active_element == self) self.document.blur();
    }

    /// Whether this node can take focus right now.
    pub fn isFocusable(self: *const Node) bool {
        return event.canFocus(self.document, self);
    }

    pub fn isElement(self: *const Node) bool {
        return switch (self.kind) {
            .element => true,
            .text => false,
        };
    }

    pub fn asElement(self: *Node) *Element {
        return switch (self.kind) {
            .element => |*element| element,
            .text => unreachable,
        };
    }

    pub fn asText(self: *Node) *Text {
        return switch (self.kind) {
            .text => |*text| text,
            .element => unreachable,
        };
    }

    /// Sets the paint-only style applied while this element is hovered, or
    /// clears it with `null`. Text nodes do not take hover styles (hit testing
    /// retargets their cells to the parent element). Hover is applied by the
    /// painter from the live DOM, so this needs no mutation notification and
    /// never invalidates layout.
    pub fn setHoverStyle(self: *Node, value: ?HoverStyle) void {
        switch (self.kind) {
            .element => |*element| element.hover_style = value,
            .text => {},
        }
    }

    /// Whether this node is in the current hover chain: the pointer target
    /// itself or one of its ancestors (CSS `:hover` semantics). Derived from
    /// `Document.hover_target` so it stays correct across reparenting.
    pub fn isHovered(self: *const Node) bool {
        const target = self.document.hover_target orelse return false;
        var current: ?*Node = target;
        while (current) |node| : (current = node.parent) {
            if (node == self) return true;
        }
        return false;
    }

    /// The computed style for this node and its ancestor declarations. Walks
    /// to the root, so prefer box styles inside layout/paint hot paths.
    pub fn computedStyle(self: *const Node) style_mod.ComputedStyle {
        return self.document.computedStyle(self);
    }

    /// The element's computed `display`, including class declarations and its
    /// tag's initial value. `display` is not inherited; an ancestor
    /// `display: none` is checked by walking the chain.
    pub fn declaredDisplay(self: *const Node) style_mod.Display {
        return switch (self.kind) {
            .element => |*element| css.resolveDisplay(
                &self.document.class_styles,
                element.classes.items,
                &element.style,
                defaultDisplay(element.tag),
            ),
            .text => .inline_,
        };
    }

    /// The inherited `visibility`, including class declarations.
    pub fn computedVisibility(self: *const Node) style_mod.Visibility {
        var current: ?*const Node = self;
        while (current) |node| : (current = node.parent) {
            switch (node.kind) {
                .element => |*element| {
                    if (css.resolveOwnVisibility(
                        &self.document.class_styles,
                        element.classes.items,
                        &element.style,
                    )) |visibility| return visibility;
                },
                .text => {},
            }
        }
        return .visible;
    }

    /// Borrows bytes until the text is replaced or the document resets.
    pub fn setTextBorrowed(self: *Node, data: []const u8) void {
        switch (self.kind) {
            .text => |*text| text.data = data,
            .element => {},
        }
        self.document.notifyMutation(self, .text);
    }

    pub fn setStyle(self: *Node, value: Style) void {
        switch (self.kind) {
            .element => |*element| element.style = value,
            .text => |*text| {
                // Text nodes only paint; layout/text-flow properties are
                // extracted into the small text payload. The browser analogue
                // is a style object resolved to CSS class properties.
                text.paint = style_mod.paintStyleOf(value);
                text.paint_ref = null;
                text.flow = style_mod.textFlowOf(value);
            },
        }
        self.document.notifyMutation(self, .style);
    }

    /// Shares a paint style object with a text node (the editor's class-cache
    /// fast path). No allocation: the cache owns the style.
    pub fn setPaintRef(self: *Node, value: *const style_mod.PaintStyle) void {
        switch (self.kind) {
            .text => |*text| text.paint_ref = value,
            .element => {},
        }
        self.document.notifyMutation(self, .style);
    }

    /// Loads an `img` element's source the way a browser does: the document's
    /// image store resolves `src` against the base path, reads or fetches it
    /// with `io`, decodes it, and the element paints it once ready. `io` is the
    /// owner-thread `ui.WorkerIo` for asynchronous loads; a plain `std.Io`
    /// performs the load inline. Unsupported or failed sources keep the `alt`
    /// text.
    pub fn setSrc(self: *Node, src: []const u8, io: std.Io) !void {
        const element = switch (self.kind) {
            .element => |*value| value,
            .text => return error.NotElement,
        };
        if (element.tag != .img) return error.NotImage;
        const document = self.document;
        const key = document.images.keyFor(src) catch null;
        if (key) |resolved| {
            const arena = self.storage.allocator();
            const data = element.tag_data orelse try arena.create(Element.TagData);
            data.* = .{ .image_key = try arena.dupe(u8, resolved) };
            element.tag_data = data;
            _ = document.images.request(src, io);
        } else {
            element.tag_data = null;
        }
        try self.setAttribute("src", src);
        document.notifyMutation(self, .style);
    }

    /// Publishes or clears an `img` element's replaced content. `null` and an
    /// invalid image fall back to the `alt` text. Other tags keep the payload
    /// but never render it. The mutation rebuilds the derived boxes, because
    /// replaced content changes the element's intrinsic size.
    pub fn setImage(self: *Node, image: ?Image) void {
        switch (self.kind) {
            .element => |*element| element.image = image,
            .text => {},
        }
        self.document.notifyMutation(self, .style);
    }

    /// The element's usable replaced image, or null for a text node, for an
    /// `img` without a payload, and for a payload that cannot be painted.
    pub fn imageContent(self: *const Node) ?Image {
        const element = switch (self.kind) {
            .element => |*value| value,
            .text => return null,
        };
        const image = element.image orelse return null;
        if (!image.valid()) return null;
        return image;
    }

    /// The `alt` text an `img` paints when it has no usable image.
    pub fn altText(self: *const Node) []const u8 {
        return self.getAttribute("alt") orelse "";
    }

    pub fn isCheckbox(self: *const Node) bool {
        return self.isElement() and self.kind.element.checkboxState() != null;
    }

    pub fn isChecked(self: *const Node) bool {
        if (!self.isElement()) return false;
        const checkbox = self.kind.element.checkboxState() orelse return false;
        return checkbox.checked orelse (self.getAttribute("checked") != null);
    }

    /// A property write updates the artwork without sending input or change.
    pub fn setChecked(self: *Node, checked: bool) void {
        self.asElement().checkboxState().?.checked = checked;
        self.updateCheckboxGlyph();
    }

    pub fn setCheckboxGlyphs(self: *Node, glyphs: CheckboxGlyphs) !void {
        // A retained text child can outlive the control that supplied its glyphs.
        const arena = self.document.arena.allocator();
        self.asElement().checkboxState().?.glyphs = .{
            .checked = try arena.dupe(u8, glyphs.checked),
            .unchecked = try arena.dupe(u8, glyphs.unchecked),
        };
        self.updateCheckboxGlyph();
    }

    fn updateCheckboxGlyph(self: *Node) void {
        const checkbox = self.asElement().checkboxState() orelse return;
        const text = self.first_child orelse return;
        if (text.kind != .text) return;
        text.asText().data = if (self.isChecked()) checkbox.glyphs.checked else checkbox.glyphs.unchecked;
        self.document.notifyMutation(text, .text);
    }

    fn clearCheckbox(self: *Node) void {
        const element = self.asElement();
        if (element.checkboxState() != null) {
            self.clearChildren();
            element.tag_data = null;
            element.focusable = false;
        }
    }

    pub fn isSelect(self: *const Node) bool {
        return switch (self.kind) {
            .element => |element| element.tag == .select,
            .text => false,
        };
    }

    pub fn isOption(self: *const Node) bool {
        return switch (self.kind) {
            .element => |element| element.tag == .option,
            .text => false,
        };
    }

    /// The select's option elements in tree order. The HTML options collection
    /// includes option descendants; this DOM has no `optgroup`, so option
    /// children are the list.
    pub fn selectOptions(self: *const Node) OptionIterator {
        return .{ .next_node = if (self.isSelect()) self.first_child else null };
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
            if (option.asElement().selected == selected) continue;
            option.asElement().selected = selected;
            changed = true;
        }
        if (changed) self.document.notifyMutation(self, .style);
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
        var child = self.first_child;
        while (child) |node| : (child = node.next) {
            switch (node.kind) {
                .text => |text| return text.data,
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
        return switch (self.kind) {
            .element => |element| element.tag == .option and element.selected,
            .text => false,
        };
    }

    /// Sets the option's selectedness. Selecting an option in a single-select
    /// deselects its siblings; deselecting one leaves the rest untouched, as
    /// assigning to the DOM `selected` property does. No events are fired.
    pub fn setOptionSelected(self: *Node, selected: bool) void {
        if (!self.isOption()) return;
        if (!self.applyOptionSelected(selected)) return;
        self.document.notifyMutation(self, .style);
    }

    fn applyOptionSelected(self: *Node, selected: bool) bool {
        if (!self.isOption()) return false;
        var changed = false;
        const element = self.asElement();
        if (element.selected != selected) {
            element.selected = selected;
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
            const element = option.asElement();
            if (!element.selected) continue;
            element.selected = false;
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
            option.asElement().selected = true;
            self.document.notifyMutation(self, .style);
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
        if (self.kind != .element) return;
        if (disabled) {
            try self.setAttribute("disabled", "");
        } else {
            self.removeAttribute("disabled");
        }
    }

    /// The paint style that applies to this text node. Elements return null;
    /// their paint flow is merged from `element.style` by the painter.
    pub fn paintStyle(self: *const Node) ?*const style_mod.PaintStyle {
        return switch (self.kind) {
            .text => |*text| text.paint_ref orelse &text.paint,
            .element => null,
        };
    }

    /// The flow overrides carried by a text node.
    pub fn textFlow(self: *const Node) style_mod.TextFlow {
        return switch (self.kind) {
            .text => |text| text.flow,
            .element => .{},
        };
    }

    /// Element style. Text nodes carry paint/flow only; use `paintStyle`.
    pub fn style(self: *const Node) *const Style {
        return switch (self.kind) {
            .element => |*element| &element.style,
            .text => unreachable,
        };
    }

    pub fn firstChild(self: *const Node) ?*Node {
        return self.first_child;
    }

    pub fn lastChild(self: *const Node) ?*Node {
        const first = self.first_child orelse return null;
        return first.prev;
    }

    pub fn nextSibling(self: *const Node) ?*Node {
        return self.next;
    }

    pub fn previousSibling(self: *const Node) ?*Node {
        const parent = self.parent orelse return null;
        if (parent.first_child == self) return null;
        return self.prev;
    }

    pub fn appendChild(self: *Node, child: *Node) !*Node {
        if (child.document != self.document) return error.WrongDocument;
        if (child == self or isAncestorOf(child, self)) return error.Cycle;
        self.detachForMove(child);
        child.ownership.awaiting_insertion = false;

        child.parent = self;
        child.next = null;
        if (self.first_child) |first| {
            const last = first.prev.?;
            last.next = child;
            child.prev = last;
            first.prev = child;
        } else {
            self.first_child = child;
            child.prev = child;
        }
        self.document.didInsertNode(child);
        self.document.notifyMutation(child, .tree);
        return child;
    }

    pub fn insertBefore(self: *Node, child: *Node, reference: ?*Node) !*Node {
        const ref = reference orelse return self.appendChild(child);
        if (ref.parent != self) return error.NotFound;
        if (child.document != self.document) return error.WrongDocument;
        if (child == self or isAncestorOf(child, self)) return error.Cycle;
        if (child == ref) return child;
        self.detachForMove(child);
        child.ownership.awaiting_insertion = false;

        child.parent = self;
        child.next = ref;
        child.prev = ref.prev;
        if (self.first_child == ref) {
            self.first_child = child;
        } else {
            ref.prev.?.next = child;
        }
        ref.prev = child;
        self.document.didInsertNode(child);
        self.document.notifyMutation(child, .tree);
        return child;
    }

    /// Returns an owning reference. Balance it with release(), including after reinsertion.
    pub fn removeChild(self: *Node, child: *Node) *Node {
        _ = child.retain();
        return self.detachChild(child, true);
    }

    fn detachForMove(destination: *Node, child: *Node) void {
        const parent = child.parent orelse {
            if (child.document.root == child) {
                child.document.root = null;
                child.document.clearDetachedHover();
                event.clearDetachedFocus(child.document);
            }
            return;
        };
        const doc = parent.document;
        const stays_connected = if (doc.root) |root| isAncestorOf(root, destination) else false;
        _ = parent.detachChild(child, !stays_connected);
    }

    fn detachChild(self: *Node, child: *Node, clear_focus: bool) *Node {
        std.debug.assert(child.parent == self);
        // Focus does not survive leaving the tree, and no blur fires for an
        // element that is already gone (Lightpanda and TermDOM both do this).
        if (clear_focus) event.clearFocusWithin(self.document, child);
        // Hover follows the pointer when a node leaves its parent.
        self.document.clearHoverWithin(child);
        const first = self.first_child.?;
        if (child == first) {
            if (child.next) |next| {
                next.prev = child.prev;
                self.first_child = next;
            } else {
                self.first_child = null;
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
        self.document.didRemoveNode(child, self);
        self.document.notifyMutation(child, .tree);
        return child;
    }

    pub fn remove(self: *Node) void {
        if (self.parent) |parent| {
            _ = parent.detachChild(self, true);
        } else if (self.document.root == self) {
            const doc = self.document;
            doc.root = null;
            doc.clearDetachedHover();
            event.clearDetachedFocus(doc);
            doc.notifyMutation(self, .tree);
        }
        self.ownership.awaiting_insertion = false;
        self.collectIfUnowned();
    }

    /// Drops the ownership of each child. Independently retained subtrees survive.
    pub fn clearChildren(self: *Node) void {
        const doc = self.document;
        if (doc.hover_target) |target| {
            if (target != self and isAncestorOf(self, target)) doc.hover_target = null;
        }
        if (self.first_child == null) return;
        if (doc.active_element) |node| if (node != self and isAncestorOf(self, node)) {
            doc.active_element = null;
        };
        if (doc.focus_start) |node| if (node != self and isAncestorOf(self, node)) {
            doc.focus_start = null;
        };
        var child = self.first_child;
        self.first_child = null;
        while (child) |current| {
            child = current.next;
            current.parent = null;
            current.next = null;
            current.prev = null;
            current.collectIfUnowned();
        }
        doc.notifyMutation(self, .tree);
    }

    pub fn appendText(self: *Node, data: []const u8) !*Node {
        const child = try self.document.createText(data);
        errdefer child.remove();
        return self.appendChild(child);
    }

    pub fn setTextContent(self: *Node, data: []const u8) !void {
        switch (self.kind) {
            .text => |*text| {
                const allocator = self.storage.allocator();
                text.data = try allocator.dupe(u8, data);
                self.document.notifyMutation(self, .text);
            },
            .element => {
                // The input slice can belong to one of the children being replaced.
                const replacement = if (data.len != 0) try self.document.createText(data) else null;
                errdefer if (replacement) |node| node.remove();
                while (self.first_child) |child| child.remove();
                if (replacement) |node| _ = try self.appendChild(node);
                self.document.notifyMutation(self, .tree);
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
        switch (node.kind) {
            .text => |text| try out.appendSlice(allocator, text.data),
            .element => {
                var child = node.first_child;
                while (child) |current| : (child = current.next) {
                    try appendTextContent(current, allocator, out);
                }
            },
        }
    }

    pub fn setAttribute(self: *Node, name: []const u8, value: []const u8) !void {
        const allocator = self.storage.allocator();
        const element = self.asElement();
        const key = try allocator.dupe(u8, name);
        const val = try allocator.dupe(u8, value);
        try element.attributes.put(allocator, key, val);
        if (element.tag == .input) {
            if (std.mem.eql(u8, name, "type")) {
                if (std.ascii.eqlIgnoreCase(value, "checkbox")) {
                    if (element.checkboxState() == null) {
                        const data = try allocator.create(Element.TagData);
                        data.* = .{ .checkbox = .{} };
                        try self.setTextContent("☐");
                        element.tag_data = data;
                        element.focusable = true;
                        self.updateCheckboxGlyph();
                    }
                } else self.clearCheckbox();
            } else if (std.mem.eql(u8, name, "checked")) self.updateCheckboxGlyph();
        }
        // The selected content attribute is the option's default selectedness.
        // A browser applies the selectedness setting algorithm when it changes.
        if (element.tag == .option and std.mem.eql(u8, name, "selected")) {
            _ = self.applyOptionSelected(true);
        }
        self.document.notifyMutation(self, .style);
    }

    pub fn getAttribute(self: *const Node, name: []const u8) ?[]const u8 {
        return switch (self.kind) {
            .element => |element| element.attributes.get(name),
            .text => null,
        };
    }

    pub fn removeAttribute(self: *Node, name: []const u8) void {
        switch (self.kind) {
            .element => |*element| _ = element.attributes.remove(name),
            .text => {},
        }
        if (self.isCheckbox()) {
            if (std.mem.eql(u8, name, "type")) self.clearCheckbox() else if (std.mem.eql(u8, name, "checked")) self.updateCheckboxGlyph();
        }
        self.document.notifyMutation(self, .style);
    }

    pub fn setPointerEvents(self: *Node, enabled: bool) void {
        if (self.kind != .element) return;
        self.asElement().pointer_events = enabled;
    }

    /// Replaces the element's class list. Class names are enum values (or
    /// plain integers) indexing the document's stylesheet.
    pub fn setClasses(self: *Node, classes: anytype) !void {
        switch (self.kind) {
            .element => |*element| {
                const allocator = self.storage.allocator();
                element.classes.clearRetainingCapacity();
                if (comptime isTuplePointer(@TypeOf(classes))) {
                    inline for (classes.*) |class| try appendClassId(element, allocator, class);
                } else {
                    for (classes) |class| try appendClassId(element, allocator, class);
                }
            },
            .text => return,
        }
        self.document.notifyMutation(self, .style);
    }

    pub fn addClass(self: *Node, class: anytype) !void {
        const id = css.classId(class);
        switch (self.kind) {
            .element => |*element| {
                if (hasClassId(element, id)) return;
                try element.classes.append(self.storage.allocator(), id);
            },
            .text => return,
        }
        self.document.notifyMutation(self, .style);
    }

    pub fn hasClass(self: *const Node, class: anytype) bool {
        const id = css.classId(class);
        return switch (self.kind) {
            .element => |element| hasClassId(&element, id),
            .text => false,
        };
    }

    pub fn removeClass(self: *Node, class: anytype) void {
        const id = css.classId(class);
        switch (self.kind) {
            .element => |*element| {
                var i: usize = 0;
                while (i < element.classes.items.len) {
                    if (element.classes.items[i] == id) {
                        _ = element.classes.orderedRemove(i);
                    } else {
                        i += 1;
                    }
                }
            },
            .text => return,
        }
        self.document.notifyMutation(self, .style);
    }

    pub fn toggleClass(self: *Node, class: anytype) !void {
        const id = css.classId(class);
        if (self.hasClass(id)) {
            self.removeClass(id);
        } else {
            try self.addClass(id);
        }
    }
};

fn appendClassId(element: *Element, allocator: std.mem.Allocator, class: anytype) !void {
    const id = css.classId(class);
    if (hasClassId(element, id)) return;
    try element.classes.append(allocator, id);
}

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

fn hasClassId(element: *const Element, id: u16) bool {
    for (element.classes.items) |item| {
        if (item == id) return true;
    }
    return false;
}

/// HTML-ish initial display for the small tag set. `img` is inline in HTML;
/// its replaced content participates in the inline flow as one atomic item.
/// `select` is an inline-block form control. `option` elements are not in the
/// page's flow: a browser renders them in the select's dropdown, so this DOM
/// keeps them out of layout and a widget renders the list.
pub fn defaultDisplay(tag: Tag) style_mod.Display {
    return switch (tag) {
        .div, .generic, .footer => .block,
        .span, .img => .inline_,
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
    return .{ .next_node = node.first_child };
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

fn isAncestorOf(ancestor: *Node, node: *Node) bool {
    var current: ?*Node = node;
    while (current) |n| {
        if (n == ancestor) return true;
        current = n.parent;
    }
    return false;
}

/// Terminal display width of one codepoint in isolation.
///
/// This is libwcwidth's `wcwidth` policy: East Asian Wide/Fullwidth scalars are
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
