// Port of `src/vs/editor/contrib/longLinesHelper/browser/longLinesHelper.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const MouseEvent = @import("../../../browser/editorBrowser.zig").EditorMouseEvent;

pub const LongLinesHelper = struct {
    pub const ID = "editor.contrib.longLinesHelper";
    editor: *Editor,
    mouse: Subscription,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor, .mouse = try editor.on_did_mouse_event.listenDisposable(self, mouseDown) };
        return self;
    }
    fn mouseDown(e: MouseEvent, self: *@This()) !void {
        const limit = self.editor.contribution_options.stop_rendering_line_after;
        if (e.event.kind == .down and limit >= 0 and e.target.type == .content_text and (e.target.position orelse return).column >= limit) {
            try self.editor.updateOption(.stopRenderingLineAfter, -1);
        }
    }
    pub fn dispose(self: *@This()) void {
        self.mouse.dispose();
        self.editor.allocator.destroy(self);
    }
};
