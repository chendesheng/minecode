// Port of `src/vs/editor/contrib/readOnlyMessage/browser/contribution.ts`.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const MessageController = @import("../../message/browser/messageController.zig").MessageController;

pub const ReadOnlyMessageController = struct {
    pub const ID = "editor.contrib.readOnlyMessageController";
    editor: *Editor,
    subscription: Subscription,

    pub fn create(editor: *Editor) !*@This() {
        const self = try editor.allocator.create(@This());
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor, .subscription = try editor.on_did_attempt_read_only_edit.listenSignal(self, onDidAttemptReadOnlyEdit) };
        return self;
    }
    fn onDidAttemptReadOnlyEdit(self: *@This()) !void {
        const e = self.editor;
        const controller = e.getContribution(MessageController) orelse return;
        if (!e.hasModel()) return;
        try controller.showMessage(e.read_only_message orelse if (e.is_simple_widget) "Cannot edit in read-only input" else "Cannot edit in read-only editor", e.getSelection().getPosition());
    }
    pub fn dispose(self: *@This()) void {
        self.subscription.dispose();
        self.editor.allocator.destroy(self);
    }
};
