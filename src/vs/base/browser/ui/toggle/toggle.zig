// Port of the checkbox control in `src/vs/base/browser/ui/toggle/toggle.ts`.
// The terminal builds on the shared `ui.Checkbox` control. The upstream
// Toggle also accepts Enter in addition to the input's native Space.
const ui = @import("ui");

pub const Toggle = struct {
    node: *ui.Node,

    pub fn create(allocator: @import("std").mem.Allocator, parent: *ui.Node, title: []const u8, checked: bool, glyphs: ui.Checkbox.Theme, style: ui.Style, change: ui.dom.Listener) !*Toggle {
        const self = try allocator.create(Toggle);
        errdefer allocator.destroy(self);
        const node = try ui.Checkbox.create(parent, .{
            .checked = checked,
            .theme = glyphs,
            .title = title,
            .style = style,
            .change = change,
        });
        self.* = .{ .node = node };
        try node.addEventListener(.{ .context = self, .key_down = keyDown });
        return self;
    }

    pub fn activate(self: *Toggle) void {
        var click = ui.MouseEvent{ .kind = .click, .button = .left };
        self.node.ownerDocument().dispatchMouse(self.node, &click);
    }

    fn keyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.key != .enter) return;
        const self: *Toggle = @ptrCast(@alignCast(context.?));
        if (self.node.isDisabled()) return;
        event.preventDefault();
        event.stopPropagation();
        self.activate();
    }
};
