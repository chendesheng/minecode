// Port of src/vs/editor/contrib/gotoSymbol/browser/link/clickLinkGesture.ts.
// Terminal mouse packets report Ctrl in place of Ctrl/Cmd. There are no
// standalone modifier key-up packets, so movement updates modifier state.
const browser = @import("../../../../browser/editorBrowser.zig");
const Modifier = @import("../../../../common/config/editorOptions.zig").MultiCursorModifier;

pub const ClickLinkGesture = struct {
    line_on_mouse_down: ?usize = null,
    pub const Action = enum { none, move, execute, cancel };

    pub fn trigger(e: browser.EditorMouseEvent, modifier: Modifier) bool {
        return if (modifier == .alt_key) e.event.mods.ctrl else e.event.mods.alt;
    }
    pub fn sideBySide(e: browser.EditorMouseEvent, modifier: Modifier) bool {
        return if (modifier == .alt_key) e.event.mods.alt else e.event.mods.ctrl;
    }
    pub fn reset(self: *@This()) void {
        self.line_on_mouse_down = null;
    }
    pub fn handle(self: *@This(), e: browser.EditorMouseEvent, modifier: Modifier) Action {
        const line = if (e.target.position) |p| p.lineNumber else null;
        const mouse = e.event;
        switch (mouse.kind) {
            .down => {
                self.line_on_mouse_down = if (mouse.button == .left and mouse.detail <= 1 and trigger(e, modifier)) line else null;
                return .none;
            },
            .up => {
                defer self.reset();
                if (self.line_on_mouse_down != null and self.line_on_mouse_down == line and (mouse.button == .left or mouse.button == .none) and mouse.detail <= 1 and trigger(e, modifier)) return .execute;
                return .cancel;
            },
            .move => return if (trigger(e, modifier) and mouse.button == .none) .move else .cancel,
            .wheel => {
                self.reset();
                return .cancel;
            },
            else => return .none,
        }
    }
};
