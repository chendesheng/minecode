// Port of the mouse path, SashState and enablement of Sash and
// MouseEventFactory from `src/vs/base/browser/ui/sash/sash.ts`.
// The terminal document root is the window event target. Capture move/up
// while dragging so controls under the pointer cannot consume the gesture.
// Terminal events carry cell coordinates and have no touch pointer IDs.
// A terminal blur or resize can lose the release. A pointercancel ends
// capture without applying a final mouse coordinate.
// Terminal sashes track hover for the resize cursor only. The highlight
// is reserved for the active drag, including while the pointer is captured.
// Resize handles accept pointer input without taking an F4 hint.
const ui = @import("ui");

pub const MouseEventFactory = struct {
    root: *ui.Node,
    listener: ui.Listener,

    pub fn init(element: *ui.Node, context: *anyopaque, handler: *const fn (?*anyopaque, *ui.MouseEvent) void) !MouseEventFactory {
        const root = element.ownerDocument().root orelse return error.ViewNotMounted;
        const listener: ui.Listener = .{
            .context = context,
            .capture = true,
            .mouse_move = handler,
            .mouse_up = handler,
            .pointer_cancel = handler,
        };
        try root.addEventListener(listener);
        errdefer _ = root.removeEventListener(listener);
        try root.setPointerCapture();
        return .{ .root = root.retain(), .listener = listener };
    }

    pub fn dispose(self: MouseEventFactory) void {
        self.root.releasePointerCapture();
        _ = self.root.removeEventListener(self.listener);
        self.root.release();
    }
};

const std = @import("std");
const css = @import("sash_css.zig");

/// Port of `IBoundarySashes` from `src/vs/base/browser/ui/sash/sash.ts`.
/// Browser boundary sashes are `Sash` objects; terminal sashes are grid layout
/// nodes, carried here opaquely. The editor lifecycle forwards and caches this
/// record and does not inspect its members.
pub const IBoundarySashes = struct {
    top: ?*anyopaque = null,
    right: ?*anyopaque = null,
    bottom: ?*anyopaque = null,
    left: ?*anyopaque = null,
};

/// Port of `SashState` from `src/vs/base/browser/ui/sash/sash.ts`.
pub const SashState = enum {
    /// Disable any UI interaction.
    disabled,
    /// Allow dragging down or to the right, depending on the sash orientation.
    at_minimum,
    /// Allow dragging up or to the left, depending on the sash orientation.
    at_maximum,
    /// Enable dragging.
    enabled,
};

/// Upstream toggles the `minimum`/`maximum`/`disabled` classes; the terminal
/// stylesheet folds orientation and state into distinct class IDs because it
/// has no compound selector matching.
pub fn stateClass(orientation: css.Class, state: SashState) ?css.Class {
    return switch (state) {
        .enabled => null,
        .disabled => .disabled,
        .at_minimum => if (orientation == .horizontal) .horizontal_minimum else .vertical_minimum,
        .at_maximum => if (orientation == .horizontal) .horizontal_maximum else .vertical_maximum,
    };
}

pub fn classesFor(orientation: css.Class, state: SashState, buffer: *[3]css.Class) []const css.Class {
    buffer[0] = .sash;
    buffer[1] = orientation;
    if (stateClass(orientation, state)) |value| {
        buffer[2] = value;
        return buffer[0..3];
    }
    return buffer[0..2];
}

pub fn pointerFor(orientation: css.Class, state: SashState) ui.Pointer {
    return css.pointer(stateClass(orientation, state) orelse orientation);
}

/// SplitView owns one separator per boundary. A grid can split the mouse
/// target into adjacent rectangles where a title shares the border row.
/// Geometry is local to the parent. Listeners outlive individual layouts.
pub fn SashContainer(comptime Boundary: type) type {
    return struct {
        const Self = @This();
        const Item = struct { node: *ui.Node, boundary: Boundary, orientation: css.Class, state: SashState };
        const Handler = *const fn (*anyopaque, Boundary, *ui.MouseEvent) void;
        items: std.ArrayList(Item) = .empty,
        count: usize = 0,
        owner: *anyopaque = undefined,
        handler: Handler = undefined,
        capture: ?MouseEventFactory = null,
        active: ?Boundary = null,
        hovered: ?Boundary = null,

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.cancel();
            self.count = 0;
            self.endLayout();
            self.items.deinit(allocator);
            self.* = .{};
        }

        pub fn cancel(self: *Self) void {
            if (self.capture) |capture| capture.dispose();
            self.capture = null;
            self.active = null;
            self.hovered = null;
        }

        pub fn beginLayout(self: *Self, owner: *anyopaque, handler: Handler) void {
            self.owner = owner;
            self.handler = handler;
            self.count = 0;
        }

        pub fn boundaryState(self: *const Self, boundary: Boundary) ?SashState {
            for (self.items.items[0..self.count]) |item| {
                if (item.boundary == boundary) return item.state;
            }
            return null;
        }

        pub fn layout(
            self: *Self,
            allocator: std.mem.Allocator,
            parent: *ui.Node,
            boundary: Boundary,
            rect: ui.Rect,
            orientation: css.Class,
            state: SashState,
        ) !void {
            if (rect.w.snap() == 0 or rect.h.snap() == 0) return;
            var created = false;
            if (self.count == self.items.items.len) {
                try self.items.ensureUnusedCapacity(allocator, 1);
                const element = try parent.appendChild(try parent.ownerDocument().createElement(.div));
                errdefer element.remove();
                try element.setAttribute("role", "separator");
                try element.setAttribute("data-hint-ignore-self", "");
                try element.addEventListener(.{
                    .context = self,
                    .mouse_down = onPointerStart,
                    .mouse_move = onPointerStart,
                    .mouse_leave = onMouseLeave,
                    .mouse_up = onPointerStart,
                    .dblclick = onPointerStart,
                });
                self.items.appendAssumeCapacity(.{ .node = element.retain(), .boundary = boundary, .orientation = orientation, .state = state });
                created = true;
            }
            const item = &self.items.items[self.count];
            self.count += 1;
            const changed = created or item.orientation != orientation or item.state != state;
            item.boundary = boundary;
            item.orientation = orientation;
            item.state = state;
            const node = item.node;
            if (node.parent != parent) _ = try parent.appendChild(node);
            if (changed) {
                var classes: [3]css.Class = undefined;
                try node.setClasses(classesFor(orientation, state, &classes));
                try node.setAttribute("aria-orientation", if (orientation == .horizontal) "horizontal" else "vertical");
                if (state == .disabled) {
                    if (self.active == null or self.active.? != boundary) {
                        if (self.hovered) |hovered| {
                            if (hovered == boundary) self.hovered = null;
                        }
                    }
                }
            }
            const style: ui.Style = .{
                .position = .absolute,
                .left = .{ .cells = @floatCast(rect.floatX()) },
                .top = .{ .cells = @floatCast(rect.floatY()) },
                .width = .{ .cells = @floatCast(rect.floatW()) },
                .height = .{ .cells = @floatCast(rect.floatH()) },
            };
            if (!std.meta.eql(style, node.style())) try node.setStyle(style);
        }

        pub fn endLayout(self: *Self) void {
            while (self.items.items.len > self.count) {
                const item = self.items.pop().?;
                if (self.hovered == item.boundary) self.hovered = null;
                item.node.remove();
                item.node.release();
            }
        }

        pub fn target(self: *const Self, node: ?*ui.Node) ?Boundary {
            for (self.items.items) |item| if (item.node == node) return item.boundary;
            return null;
        }

        fn onMouseLeave(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            if (self.hovered == self.target(event.current_target)) self.hovered = null;
        }

        fn onPointerStart(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const node = event.current_target orelse return;
            const boundary = self.target(node) orelse return;
            event.preventDefault();
            event.stopPropagation();
            if ((self.boundaryState(boundary) orelse .enabled) == .disabled) return;
            if (event.kind == .move) self.hovered = boundary;
            if (event.kind == .down and event.button == .left and self.capture == null) {
                self.capture = MouseEventFactory.init(node, self, onPointerChange) catch return;
                self.active = boundary;
            }
            const window = node.ownerDocument().defaultView();
            self.handler(self.owner, boundary, event);
            if (window) |surface| surface.pointer = self.pointer() orelse .default;
        }

        fn onPointerChange(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const boundary = self.active orelse return;
            event.stopPropagation();
            const window = event.current_target.?.ownerDocument().defaultView();
            self.handler(self.owner, boundary, event);
            if (event.kind == .cancel) {
                self.cancel();
                return;
            }
            if (event.kind == .up) {
                self.cancel();
                if (window) |surface| {
                    _ = surface.updateHoverAt(event.x, event.y) catch return;
                    self.hovered = self.target(surface.document().hoverTarget());
                }
            }
            if (window) |surface| surface.pointer = self.pointer() orelse .default;
        }

        pub fn pointer(self: *const Self) ?ui.Pointer {
            const boundary = self.active orelse self.hovered orelse return null;
            for (self.items.items) |item| {
                if (item.boundary == boundary) return pointerFor(item.orientation, item.state);
            }
            return null;
        }
    };
}
