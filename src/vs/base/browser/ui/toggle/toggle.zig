// Port of the checkbox control in `src/vs/base/browser/ui/toggle/toggle.ts`.
// The terminal uses a DOM checkbox input with themed cell artwork. The
// upstream Toggle also accepts Enter in addition to the input's native Space.
const ui = @import("ui");

pub const Toggle = struct {
    node: *ui.Node,

    pub fn create(allocator: @import("std").mem.Allocator, parent: *ui.Node, title: []const u8, checked: bool, glyphs: ui.dom.CheckboxGlyphs, style: ui.Style, change: ui.dom.Listener) !*Toggle {
        const doc = parent.ownerDocument();
        const self = try allocator.create(Toggle);
        const node = try doc.createElement(.input);
        self.* = .{ .node = node };
        if (checked) try node.setAttribute("checked", "");
        try node.setAttribute("type", "checkbox");
        try node.setCheckboxGlyphs(glyphs);
        try node.setAttribute("aria-label", title);
        try node.setAttribute("title", title);
        try node.setStyle(style);
        try node.addEventListener(change);
        try node.addEventListener(.{ .context = self, .key_down = keyDown });
        _ = try parent.appendChild(node);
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
