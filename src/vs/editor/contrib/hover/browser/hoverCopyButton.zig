// Port of `src/vs/editor/contrib/hover/browser/hoverCopyButton.ts`.
// Terminal adaptation: reserve two cells for a copy control on the part's
// first row. Its paint visibility follows part hover/focus; the terminal
// button owns its own pointer and keyboard activation.
const ui = @import("ui");
const hover_css = @import("hover_css.zig");
const IClipboardService = @import("../../../../platform/clipboard/common/clipboardService.zig").IClipboardService;

pub const HoverCopyButton = struct {
    pub const width: usize = 2;

    pub fn build(doc: *ui.Document, part: *ui.Node, left: usize, focused: bool, clipboard: ?IClipboardService, content: []const u8) !void {
        const button = try doc.createElement(.button);
        try button.setAttribute("type", "button");
        try button.setAttribute("role", "button");
        try button.addClass(hover_css.Class.hover_copy_button);
        try button.setAttribute("data-hover-copy", "true");
        try button.setAttribute("aria-label", "Copy");
        button.setFocusable(true);
        try button.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(left) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = width },
            .height = .{ .cells = 1 },
            .visibility = if (focused) .visible else .hidden,
        });
        try part.setHoverStyle(.{ .visibility = .visible });
        _ = try button.appendChild(try doc.createText("⧉"));
        if (clipboard) |service| {
            const allocator = doc.arena.allocator();
            const action = try allocator.create(HoverCopyButton);
            action.* = .{ .clipboard = service, .content = try allocator.dupe(u8, content) };
            try button.addEventListener(.{ .context = action, .click = onClick, .key_down = onKey });
        }
        _ = try part.appendChild(button);
    }

    clipboard: IClipboardService,
    content: []const u8,

    fn copy(self: *const HoverCopyButton) void {
        if (self.content.len > 0) self.clipboard.writeText(self.content) catch {};
    }

    fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *HoverCopyButton = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.copy();
    }

    fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        if (event.key != .enter and !(event.key == .char and event.key.char == ' ')) return;
        const self: *HoverCopyButton = @ptrCast(@alignCast(context orelse return));
        event.preventDefault();
        event.stopPropagation();
        self.copy();
    }
};
