// Port of `src/vs/editor/contrib/colorPicker/browser/hoverColorPicker/hoverColorPickerContribution.ts`.
// Injected cells already hit-test to the model range, without a DOM column shift.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../../base/common/event.zig").SignalSubscription;

const Mouse = @import("../../../../browser/editorBrowser.zig").EditorMouseEvent;
const Hover = @import("../../../../contrib/hover/browser/contentHoverController.zig").ContentHoverController;
pub const HoverColorPickerContribution = struct {
    pub const ID = "editor.contrib.colorContribution";
    editor: *Editor,
    listener: Subscription,
    pub fn create(e: *Editor) !*@This() {
        const self = try e.allocator.create(@This());
        errdefer e.allocator.destroy(self);
        self.* = .{ .editor = e, .listener = try e.on_did_mouse_event.listenDisposable(self, onMouseDown) };
        return self;
    }
    fn onMouseDown(ev: Mouse, self: *@This()) !void {
        if (ev.event.kind != .down or self.editor.contribution_options.color_decorators_activated_on == .hover or !@import("hoverColorPicker.zig").isOnColorDecorator(ev.target)) return;
        const controller = self.editor.getContribution(Hover) orelse return;
        if (controller.isColorPickerVisible()) return;
        const range = ev.target.range orelse return;
        controller.showContentHover(range, .immediate, .click, false);
        ev.event.preventDefault();
    }
    pub fn dispose(self: *@This()) void {
        self.listener.dispose();
        self.editor.allocator.destroy(self);
    }
};
