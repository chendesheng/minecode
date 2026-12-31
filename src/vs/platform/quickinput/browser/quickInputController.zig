// Port of the mounted widget and focus lifecycle in
// src/vs/platform/quickinput/browser/quickInputController.ts.
const ui = @import("ui");
const css = @import("media/quickInput_css.zig");

pub const QuickInputController = struct {
    container: ?*ui.Node = null,
    previous_focus: ?*ui.Node = null,
    visible: bool = false,

    pub fn getUI(self: *QuickInputController, parent: *ui.Node) !*ui.Node {
        if (self.container) |container| {
            if (container.parent != parent) _ = try parent.appendChild(container);
            return container;
        }
        const doc = parent.ownerDocument();
        _ = try doc.registerSheet(css.sheet);
        _ = try doc.registerSheet(@import("../../../base/browser/ui/keybindingLabel/keybindingLabel_css.zig").sheet);
        const container = try doc.createElement(.div);
        errdefer container.remove();
        try container.setStyle(.{ .display = .none });
        try container.addClass(css.Class.widget);
        try container.setAttribute("data-overlay", "quick-input");
        try container.setTestId("quick-input");
        container.setFocusable(true);
        try container.setTabIndex(-1);
        _ = try parent.appendChild(container);
        self.container = container.retain();
        return container;
    }

    pub fn show(self: *QuickInputController, parent: *ui.Node) !*ui.Node {
        const container = try self.getUI(parent);
        if (!self.visible) {
            self.previous_focus = if (parent.ownerDocument().focusedElement()) |active| active.retain() else null;
            self.visible = true;
        }
        return container;
    }

    /// Returns true when the invoking element is gone and the host should focus its active part.
    pub fn hide(self: *QuickInputController) bool {
        if (!self.visible) return false;
        self.visible = false;
        const container = self.container.?;
        defer {
            if (self.previous_focus) |node| node.release();
            self.previous_focus = null;
        }
        var active = container.ownerDocument().focusedElement();
        while (active) |node| : (active = node.parent) {
            if (node == container) break;
        }
        container.setStyle(.{ .display = .none }) catch unreachable; // visible container already owns inline style
        if (active == null) return false;
        var previous = self.previous_focus;
        while (previous) |node| : (previous = node.parent) {
            if (node.focus()) return false;
        }
        container.ownerDocument().blur();
        return true;
    }

    pub fn deinit(self: *QuickInputController) void {
        if (self.previous_focus) |node| node.release();
        if (self.container) |container| {
            container.remove();
            container.release();
        }
    }
};
