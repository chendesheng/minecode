// Port of `src/vs/editor/contrib/colorPicker/browser/standaloneColorPicker/standaloneColorPickerController.ts`.
const std = @import("std");
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;

const Widget = @import("../colorPickerWidget.zig").ColorPickerWidget;
const ViewBinding = @import("../../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
pub const StandaloneColorPickerController = struct {
    pub const ID = "editor.contrib.standaloneColorPickerController";
    widget: Widget = undefined,
    provider: @import("../defaultDocumentColorProvider.zig").DefaultDocumentColorProvider = .{},
    pub fn create(e: *Editor) !*@This() {
        const self = try e.allocator.create(@This());
        errdefer e.allocator.destroy(self);
        self.* = .{};
        try self.widget.init(e, true);
        return self;
    }
    pub fn dispose(self: *@This()) void {
        const a = self.widget.editor.allocator;
        self.widget.deinit();
        a.destroy(self);
    }
    pub fn showOrFocus(self: *@This()) !void {
        const e = self.widget.editor;
        if (!e.hasModel()) return;
        if (self.widget.visible) return self.widget.focus();
        const range = @import("../colorPickerParticipantUtils.zig").selectionRange(e.getSelection());
        try self.widget.show(.{ .provider = self.provider.interface(), .color_info = .{ .range = range, .color = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1 } } });
    }
    pub fn hide(self: *@This()) !void {
        try self.widget.hide();
        if (ViewBinding.currentView(self.widget.editor)) |v| v.focusEditor();
    }
    pub fn insertColor(self: *@This()) !void {
        try self.widget.insert();
    }
};
