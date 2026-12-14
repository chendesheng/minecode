// Port of `src/vs/editor/contrib/placeholderText/browser/placeholderTextContribution.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const ui = @import("ui");
const OverlayWidget = @import("../../../browser/observableCodeEditor.zig").OverlayWidget;
const browser = @import("../../../browser/editorBrowser.zig");
const css = @import("placeholderText_css.zig");
pub const PlaceholderTextContribution = struct {
    pub const ID = "editor.contrib.placeholderText";
    pub const widget_id = "editorPlaceholder";
    editor: *Editor,
    overlay: OverlayWidget = undefined,
    listeners: [4]?Subscription = @splat(null),
    visible: bool = false,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        try self.overlay.createOverlayWidget(editor, self);
        errdefer self.release();
        self.listeners[0] = try editor.on_did_change_model.listenSignal(self, update);
        self.listeners[1] = try editor.on_did_change_model_content.listenSignal(self, update);
        self.listeners[2] = try editor.on_did_change_configuration.listenSignal(self, update);
        self.listeners[3] = try editor.on_did_layout_change.listenSignal(self, update);
        try self.update();
        return self;
    }
    fn update(self: *@This()) !void {
        const e = self.editor;
        self.visible = e.placeholder != null and e.placeholder.?.len != 0 and e.hasModel() and e.model.getValueLength(null, false) == 0;
        if (self.visible or self.overlay.visible) try self.overlay.setVisible(true);
    }
    pub fn coordinates(self: *@This(), _: usize, _: usize, _: usize, _: usize) ?browser.OverlayWidgetCoordinates {
        return .{ .left = self.editor.gutterWidth(), .top = @intFromFloat(self.editor.view_layout.getVerticalOffsetForLineNumber(1, true)) };
    }
    pub fn width(self: *@This(), _: usize) usize {
        return if (self.visible) self.editor.textAreaWidth() else 0;
    }
    pub fn build(self: *@This(), doc: *ui.Document) !*ui.Node {
        const node = try doc.createElement(.div);
        try node.addClass(css.Class.editorPlaceholder);
        _ = try node.appendChild(try doc.createText(self.editor.placeholder orelse ""));
        return node;
    }
    pub fn updateNode(self: *@This(), _: *ui.Document, node: *ui.Node) !bool {
        const value = self.editor.placeholder orelse "";
        if (node.firstChild()) |text| if (std.mem.eql(u8, text.textData(), value)) return false;
        try node.setTextContent(value);
        return true;
    }
    fn release(self: *@This()) void {
        for (self.listeners) |l| if (l) |sub| sub.dispose();
        self.overlay.dispose();
    }
    pub fn dispose(self: *@This()) void {
        self.release();
        self.editor.allocator.destroy(self);
    }
};
