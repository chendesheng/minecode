// Port of `src/vs/editor/contrib/hover/browser/hoverCopyButton.ts`.
// Terminal adaptation: reserve two cells for a copy control on the part's
// first row. Its paint visibility follows part hover/focus; the terminal
// button owns pointer and keyboard activation. Minecode also shows the
// Markdown preview's green check after a successful clipboard write.
const ui = @import("ui");
const hover_css = @import("hover_css.zig");
const IClipboardService = @import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService;

pub const HoverCopyButton = struct {
    pub const width = ui.CopyButton.width;

    clipboard: IClipboardService,
    feedback: *ui.CopyButton.State,

    pub fn build(self: HoverCopyButton, doc: *ui.Document, part: *ui.Node, left: usize, focused: bool, index: usize, content: []const u8) !void {
        const allocator = doc.arena.allocator();
        const action = try allocator.create(Action);
        action.* = .{ .clipboard = self.clipboard, .content = try allocator.dupe(u8, content) };
        const button = try ui.CopyButton.create(part, .{
            .left = left,
            .visible = focused,
            // Focusing the part on press would remount it before mouseup.
            .focus_on_press = false,
            .state = self.feedback,
            .index = index,
        }, .{ .context = action, .callback = onCopy });
        try button.addClass(hover_css.Class.hover_copy_button);
        try button.setAttribute("data-hover-copy", "true");
    }

    const Action = struct {
        clipboard: IClipboardService,
        content: []const u8,
    };

    fn onCopy(context: ?*anyopaque, button: *ui.CopyButton) void {
        const action: *const Action = @ptrCast(@alignCast(context.?));
        if (action.content.len == 0) return;
        action.clipboard.writeText(action.content) catch return;
        button.didCopy();
    }
};
