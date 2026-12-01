//! Window-level popup overlay stack.
//!
//! The workbench paints a dedicated overlay surface after the UI surface and
//! the cell-content rects (terminal, images, cell-border frames). Popups never
//! live in the main document, because their z-order must be above cells the
//! main surface does not paint and because a popup owns a temporary focus
//! scope. This mirrors the browser context view: popups are appended to a
//! root overlay container, a modal popup blocks the rest of the window, and
//! closing the last popup restores the element that was focused before it
//! opened.
//!
//! The stack is explicit. The host still routes keys to the open widget until
//! that widget migrates to DOM listeners; the overlay stores the nodes and the
//! focus-restore target either way.

const std = @import("std");
const dom = @import("../dom/dom.zig");

pub const Overlay = struct {
    allocator: std.mem.Allocator,
    doc: *dom.Document,
    root: *dom.Node,
    stack: std.array_list.Managed(*dom.Node),
    /// Set while the top popup is modal; focus navigation is confined to the
    /// popup's subtree.
    modal: bool = false,
    /// The element that owned DOM focus before the first popup opened.
    restore_focus: ?*dom.Node = null,

    pub fn init(allocator: std.mem.Allocator, doc: *dom.Document, root: *dom.Node) Overlay {
        return .{
            .allocator = allocator,
            .doc = doc,
            .root = root,
            .stack = std.array_list.Managed(*dom.Node).init(allocator),
        };
    }

    /// Detaches and destroys any remaining popup nodes. The overlay root is
    /// owned by the surface document, not by this struct.
    pub fn deinit(self: *Overlay) void {
        while (self.stack.items.len > 0) {
            const node = self.stack.pop().?;
            if (!node.recycled) self.doc.destroy(node);
        }
        self.stack.deinit();
        self.modal = false;
        self.restore_focus = null;
    }

    /// Pushes an already-built popup node. The first popup records the current
    /// DOM focus so the last close can restore it. `modal` replaces the flag
    /// for the top popup.
    pub fn open(self: *Overlay, node: *dom.Node, modal: bool) !void {
        if (self.stack.items.len == 0) self.restore_focus = self.doc.activeElement();
        if (node.parent != self.root) _ = try self.root.appendChild(node);
        try self.stack.append(node);
        self.modal = modal;
    }

    /// Removes the top popup and returns it for reuse or destruction. Closing
    /// the last popup restores the previously focused element.
    pub fn close(self: *Overlay) ?*dom.Node {
        const node = self.stack.pop() orelse return null;
        node.remove();
        if (self.stack.items.len == 0) {
            self.modal = false;
            if (self.restore_focus) |target| {
                if (!target.recycled) _ = self.doc.focus(target);
            }
            self.restore_focus = null;
        } else {
            self.modal = false;
        }
        return node;
    }

    pub fn top(self: *const Overlay) ?*dom.Node {
        if (self.stack.items.len == 0) return null;
        return self.stack.items[self.stack.items.len - 1];
    }

    pub fn isEmpty(self: *const Overlay) bool {
        return self.stack.items.len == 0;
    }

    /// The focus scope for the top popup, or the overlay root when empty.
    pub fn focusScope(self: *const Overlay) *dom.Node {
        return self.top() orelse self.root;
    }
};
