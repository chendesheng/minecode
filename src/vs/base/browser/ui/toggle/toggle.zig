// Port of the checkbox control in `src/vs/base/browser/ui/toggle/toggle.ts`.
// Unicode ballot boxes replace the codicon and CSS border in a terminal cell.
const ui = @import("ui");

pub const Toggle = struct {
    node: *ui.Node,
    checked: bool,
    context: *anyopaque,
    on_change: *const fn (*anyopaque, bool) void,

    pub fn create(parent: *ui.Node, title: []const u8, checked: bool, style: ui.Style, context: *anyopaque, on_change: *const fn (*anyopaque, bool) void) !*Toggle {
        const doc = parent.document;
        const self = try doc.arena.allocator().create(Toggle);
        const node = try doc.createElement(.div);
        self.* = .{ .node = node, .checked = checked, .context = context, .on_change = on_change };
        node.asElement().focusable = true;
        try node.setAttribute("role", "checkbox");
        try node.setAttribute("aria-label", title);
        try node.setAttribute("title", title);
        node.setStyle(style);
        try self.setChecked(checked);
        try node.addEventListener(.{ .context = self, .click = click, .key_down = keyDown });
        _ = try parent.appendChild(node);
        return self;
    }

    pub fn setChecked(self: *Toggle, checked: bool) !void {
        self.checked = checked;
        try self.node.setAttribute("aria-checked", if (checked) "true" else "false");
        try self.node.setTextContent(if (checked) "☑" else "☐");
    }

    pub fn activate(self: *Toggle) void {
        self.setChecked(!self.checked) catch return;
        self.on_change(self.context, self.checked);
    }

    fn click(context: ?*anyopaque, event: *ui.MouseEvent) void {
        if (event.button != .left) return;
        const self: *Toggle = @ptrCast(@alignCast(context.?));
        event.preventDefault();
        event.stopPropagation();
        self.activate();
    }

    fn keyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        switch (event.key) {
            .enter => {},
            .char => |c| if (c != ' ') return,
            .text => |t| if (!@import("std").mem.eql(u8, t, " ")) return,
            else => return,
        }
        const self: *Toggle = @ptrCast(@alignCast(context.?));
        event.preventDefault();
        event.stopPropagation();
        self.activate();
    }
};
