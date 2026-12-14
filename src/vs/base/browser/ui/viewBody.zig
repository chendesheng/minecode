// Terminal adaptation of a view's body container. Its element belongs to the
// parent document and clips visible rows to the view's assigned rectangle.
const std = @import("std");
const ui = @import("ui");

pub const ViewBody = struct {
    element: ?*ui.Node = null,

    pub fn mount(self: *ViewBody, parent: *ui.Node) !void {
        const element = self.element orelse create: {
            const node = try parent.ownerDocument().createElement(.div);
            self.element = node.retain();
            break :create node;
        };
        if (element.parent != parent) _ = try parent.appendChild(element);
    }

    pub fn deinit(self: *ViewBody) void {
        if (self.element) |element| {
            element.remove();
            element.release();
            self.element = null;
        }
    }

    pub fn layout(self: *ViewBody, x: usize, y: usize, width: usize, height: usize, background: ?ui.Color) !*ui.Node {
        const element = self.element orelse return error.ViewNotMounted;
        const parent = element.parent orelse return error.ViewNotMounted;
        try parent.ownerDocument().defaultView().?.ensureLayout();
        const origin = parent.boundingRect();
        const style: ui.Style = .{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x -| origin.x.snap()) },
            .top = .{ .cells = @floatFromInt(y -| origin.y.snap()) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = background,
            .overflow = .hidden,
        };
        if (!std.meta.eql(element.style(), style)) try element.setStyle(style);
        return element;
    }

    pub fn update(self: *ViewBody, x: usize, y: usize, width: usize, height: usize, background: ?ui.Color) !*ui.Node {
        const element = try self.layout(x, y, width, height, background);
        element.clearChildren();
        return element;
    }

    pub fn paint(self: *ViewBody, grid: ?*ui.CellGrid) !void {
        const element = self.element orelse return;
        try element.ownerDocument().defaultView().?.paintElementInto(element, grid orelse return);
    }
};
