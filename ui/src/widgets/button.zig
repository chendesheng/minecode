//! Focusable terminal button. Pointer clicks and Enter/Space use the same action.
const std = @import("std");
const dom = @import("../dom/dom.zig");
const style = @import("../style/style.zig");

pub const Button = struct {
    pub fn create(parent: *dom.Node, label: []const u8, normal: style.Style, hover: style.Color, action: dom.Listener) !*dom.Node {
        return createWithText(parent, label, label, normal, hover, action);
    }

    /// Icon buttons use a descriptive accessible label and separate visible text.
    pub fn createWithText(parent: *dom.Node, label: []const u8, text: []const u8, normal: style.Style, hover: ?style.Color, action: dom.Listener) !*dom.Node {
        const node = try parent.ownerDocument().createElement(.button);
        node.setFocusable(true);
        try node.setAttribute("role", "button");
        try node.setAttribute("aria-label", label);
        try node.setStyle(normal);
        if (hover) |background| try node.setHoverStyle(.{ .background = background });
        try node.setTextContent(text);
        try node.addEventListener(action);
        try node.addEventListener(.{ .context = node, .key_down = onKey });
        _ = try parent.appendChild(node);
        return node;
    }

    fn onKey(ctx: ?*anyopaque, event: *dom.KeyEvent) void {
        switch (event.key) {
            .enter => {},
            .char => |ch| if (ch != ' ') return,
            .text => |text| if (!std.mem.eql(u8, text, " ")) return,
            else => return,
        }
        event.preventDefault();
        event.stopPropagation();
        const node: *dom.Node = @ptrCast(@alignCast(ctx.?));
        var click = dom.MouseEvent{ .kind = .click, .button = .left };
        node.ownerDocument().dispatchMouse(node, &click);
    }
};
