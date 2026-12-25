// Port of addCodeBlockCopyButtons in
// vscode/extensions/markdown-language-features/preview-src/index.ts.
// Virtual rows share one pre > code per block. The sibling button uses the
// terminal copy glyph and selection flash in place of SVG and a checkmark.
// Copy uses the full decoded block because offscreen rows have no DOM nodes.
const std = @import("std");
const ui = @import("ui");
const markdown = @import("../../../vs/editor/common/markdown/markdownTerminalRenderer.zig");
const document = @import("../src/preview/documentRenderer.zig");
const IClipboardService = @import("../../../vs/platform/clipboard/common/clipboardService.zig").IClipboardService;

/// Both preview surfaces visit rows in document order. The visible range
/// can start inside a code block, even below the button's padding row.
pub const CodeBlocks = struct {
    left: usize,
    top: usize = 0,
    width: usize,
    first_row: usize = 0,
    end_row: usize,
    background: ?ui.Color,
    copy_button: ?CopyButton,
    index: usize = 0,
    code: ?*ui.Node = null,

    pub fn mountRow(self: *CodeBlocks, renderer: *markdown.Dom, root: *ui.Node, layout: *const document.Document, row_index: usize, style: ui.Style, divider: ui.Color) !?markdown.Mounted {
        while (self.index < layout.code_blocks.len and layout.code_blocks[self.index].end_row <= row_index) {
            self.index += 1;
            self.code = null;
        }
        if (self.index >= layout.code_blocks.len) return null;
        const block = layout.code_blocks[self.index];
        const first = @max(self.first_row, block.start_row);
        const width = self.width -| block.indent;
        if (width == 0) return null;
        if (self.code == null) {
            const content = layout.rows[block.content_start_row];
            const code = try renderer.mountCodeBlock(root, content, .{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(self.left + block.indent) },
                .top = .{ .cells = @floatFromInt(self.top + (first - self.first_row)) },
                .width = .{ .cells = @floatFromInt(width) },
                .height = .{ .cells = @floatFromInt(@min(self.end_row, block.end_row) - first) },
                .background = content.background orelse self.background,
                .pointer = .text,
                .user_select = .text,
            });
            self.code = code;
            if (self.copy_button) |button| {
                if (first == block.start_row) try addCodeBlockCopyButton(code, self.index, width, style.color, button);
            }
        }
        const row = layout.rows[row_index];
        if (row.padding) return null;
        var geometry = style;
        // Selection columns include list and quote prefixes. These can
        // extend to the left of the pre, outside its painted background.
        geometry.left = .{ .cells = @as(f32, @floatFromInt(row.indent)) - @as(f32, @floatFromInt(block.indent)) };
        geometry.top = .{ .cells = @floatFromInt(row_index - first) };
        geometry.background = null;
        return try renderer.mountCodeRow(self.code.?, row, geometry, divider);
    }
};

pub const CopyButton = struct {
    listener: ui.Listener,
    hover_background: ?ui.Color,
};

fn addCodeBlockCopyButton(code: *ui.Node, index: usize, width: usize, foreground: ?ui.Color, options: CopyButton) !void {
    const pre = code.parent.?;
    const doc = pre.ownerDocument();
    try pre.setHoverStyle(.{ .visibility = .visible });
    const button = try doc.createElement(.button);
    try button.setAttribute("type", "button");
    try button.setAttribute("role", "button");
    try button.setAttribute("aria-label", "Copy code block");
    try button.setAttribute("data-code-block-copy", "true");
    var index_buffer: [24]u8 = undefined;
    try button.setAttribute("data-code-block", std.fmt.bufPrint(&index_buffer, "{d}", .{index}) catch unreachable);
    button.setFocusable(true);
    const button_width: usize = 2;
    try button.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(width -| button_width -| document.code_block_padding) },
        .top = .{ .cells = 0 },
        .width = .{ .cells = @floatFromInt(@min(width, button_width)) },
        .height = .{ .cells = 1 },
        .visibility = .hidden,
        .pointer = .pointer,
        .user_select = .none,
        .text_align = .center,
        .color = foreground,
    });
    if (options.hover_background) |background| try button.setHoverStyle(.{ .background = background });
    _ = try button.appendChild(try doc.createText("⧉"));
    try button.addEventListener(options.listener);
    _ = try pre.appendChild(button);
}

pub fn copyListener(owner: anytype, comptime copy: fn (@TypeOf(owner), usize) void) ui.Listener {
    const Listener = struct {
        fn activate(context: ?*anyopaque, event: anytype) void {
            event.preventDefault();
            event.stopPropagation();
            const button = event.current_target orelse return;
            const value = button.getAttribute("data-code-block") orelse return;
            const index = std.fmt.parseInt(usize, value, 10) catch return;
            copy(@ptrCast(@alignCast(context orelse return)), index);
        }

        fn onClick(context: ?*anyopaque, event: *ui.MouseEvent) void {
            activate(context, event);
        }

        fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
            switch (event.key) {
                .enter => {},
                .char => |ch| if (ch != ' ') return,
                .text => |text| if (!std.mem.eql(u8, text, " ")) return,
                else => return,
            }
            activate(context, event);
        }

        fn stopSelection(_: ?*anyopaque, event: *ui.MouseEvent) void {
            event.stopPropagation();
        }
    };
    return .{
        .context = owner,
        .mouse_down = Listener.stopSelection,
        .mouse_up = Listener.stopSelection,
        .click = Listener.onClick,
        .key_down = Listener.onKeyDown,
    };
}

pub fn copyCodeBlock(layout: *const document.Document, index: usize, clipboard: IClipboardService, selection: *ui.text_selection.Projection) void {
    if (index >= layout.code_blocks.len) return;
    const block = layout.code_blocks[index];
    clipboard.writeText(block.text) catch return;
    if (block.content_end_row > block.content_start_row) {
        selection.flashRows(block.content_start_row, block.content_end_row - 1);
    }
}
