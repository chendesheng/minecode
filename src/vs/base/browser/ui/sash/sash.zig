// Port of the mouse path of Sash and MouseEventFactory from `src/vs/base/browser/ui/sash/sash.ts`.
// The terminal document root is the window event target. Capture move/up
// while dragging so controls under the pointer cannot consume the gesture.
// Terminal events carry cell coordinates and have no touch pointer IDs.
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

/// SplitView owns one separator per boundary. A grid can split the mouse
/// target into adjacent rectangles where a title shares the border row.
/// Geometry is local to the parent. Listeners outlive individual layouts.
pub fn SashContainer(comptime Boundary: type) type {
    return struct {
        const Self = @This();
        const Item = struct { node: *ui.Node, boundary: Boundary, class: css.Class };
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

        pub fn layout(self: *Self, allocator: std.mem.Allocator, parent: *ui.Node, boundary: Boundary, rect: ui.Rect, class: css.Class) !void {
            if (rect.w.snap() == 0 or rect.h.snap() == 0) return;
            if (self.count == self.items.items.len) {
                try self.items.ensureUnusedCapacity(allocator, 1);
                const element = try parent.appendChild(try parent.ownerDocument().createElement(.div));
                errdefer element.remove();
                try element.setAttribute("role", "separator");
                try element.addEventListener(.{
                    .context = self,
                    .mouse_down = onPointerStart,
                    .mouse_move = onPointerStart,
                    .mouse_up = onPointerStart,
                    .dblclick = onPointerStart,
                });
                self.items.appendAssumeCapacity(.{ .node = element.retain(), .boundary = boundary, .class = class });
            }
            const item = &self.items.items[self.count];
            self.count += 1;
            item.boundary = boundary;
            item.class = class;
            const node = item.node;
            if (node.parent != parent) _ = try parent.appendChild(node);
            if (!node.hasClass(class)) {
                try node.setClasses(&[_]css.Class{ .sash, class });
                try node.setAttribute("aria-orientation", if (class == .horizontal) "horizontal" else "vertical");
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
                item.node.remove();
                item.node.release();
            }
        }

        pub fn target(self: *const Self, node: ?*ui.Node) ?Boundary {
            for (self.items.items) |item| if (item.node == node) return item.boundary;
            return null;
        }

        fn onPointerStart(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const node = event.current_target orelse return;
            const boundary = self.target(node) orelse return;
            event.preventDefault();
            event.stopPropagation();
            if (event.kind == .move) self.hovered = boundary;
            if (event.kind == .down and event.button == .left and self.capture == null) {
                self.capture = MouseEventFactory.init(node, self, onPointerChange) catch return;
                self.active = boundary;
            }
            self.handler(self.owner, boundary, event);
        }

        fn onPointerChange(context: ?*anyopaque, event: *ui.MouseEvent) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const boundary = self.active orelse return;
            event.stopPropagation();
            const window = event.current_target.?.ownerDocument().defaultView();
            self.handler(self.owner, boundary, event);
            if (event.kind == .up) {
                self.cancel();
                if (window) |surface| self.hovered = self.target(surface.elementFromPoint(event.x, event.y) catch null);
            }
        }

        pub fn pointer(self: *const Self) ?ui.Pointer {
            const boundary = self.active orelse self.hovered orelse return null;
            for (self.items.items) |item| {
                if (item.boundary == boundary) return css.pointer(item.class);
            }
            return null;
        }
    };
}
