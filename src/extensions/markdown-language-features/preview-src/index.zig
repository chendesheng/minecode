// Port of addCodeBlockCopyButtons in
// vscode/extensions/markdown-language-features/preview-src/index.ts.
// Virtual rows share one pre > code per block. The sibling button uses the
// themed copy and check codicons. Leaving the pre resets the check instead
// of the webview timeout, independently of the selection flash.
// Copy uses the full decoded block because offscreen rows have no DOM nodes.
// Minecode adds a sibling action to toggle wrapping across this preview.
// It shares Copy's hover container and leaves the source editor untouched.
const std = @import("std");
const ui = @import("ui");
const markdown = @import("../../../vs/editor/common/markdown/markdownTerminalRenderer.zig");
const document = @import("../src/preview/documentRenderer.zig");
const IClipboardService = @import("../../../vs/platform/clipboard/common/clipboardService.zig").IClipboardService;
const icons = @import("../../../vs/platform/theme/common/iconPresentation.zig");
const Codicon = @import("../../../vs/base/common/codicons.zig").Codicon;

pub fn addCodeBlockWrapButton(copy: *ui.Node, wrapped: bool, presenter: ?icons.IIconPresenter, action: ui.Listener) !void {
    const doc = copy.ownerDocument();
    const gui = doc.viewport.mode == .gui;
    // Show the action the button will perform.
    const label = if (wrapped) "Disable wrapping for all code blocks" else "Wrap all code blocks";
    const artwork = if (wrapped) "\u{f0bdf}" else "\u{f05b6}";
    const icon = icons.codicon(Codicon.wordWrap, if (wrapped) "→" else "↩").withNerdArtwork(artwork);
    const glyph = if (gui) artwork else if (presenter) |theme| theme.resolveIcon(icon) else icon.fallback;

    // Copy already accounts for the platform's right inset and button width.
    var style = copy.style();
    if (gui) {
        style.width = .{ .px = 24 };
        style.translate_x = (style.translate_x orelse 0) - 30 / @max(1, @as(f32, @floatCast(doc.viewport.cell_width.toFloat())));
    } else {
        style.translate_x = (style.translate_x orelse 0) - ui.CopyButton.width;
    }
    const button = try ui.Button.createWithText(copy.parent.?, label, glyph, style, null, action);
    try button.setHoverStyle(copy.hoverStyle());
    try button.setAttribute("type", "button");
    try button.setAttribute("title", label);
    try button.setAttribute("data-code-block-wrap", "true");
    if (gui) _ = try ui.Icon.setContent(button, glyph, style.color, 16);
}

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
    action: ui.CopyButton.Action,
    hover_background: ?ui.Color,
    feedback: *ui.CopyButton.State,
};

fn addCodeBlockCopyButton(code: *ui.Node, index: usize, width: usize, foreground: ?ui.Color, options: CopyButton) !void {
    const button = try ui.CopyButton.create(code.parent.?, .{
        .label = "Copy code block",
        .left = width -| ui.CopyButton.width -| document.code_block_padding,
        .cells = @min(width, ui.CopyButton.width),
        .foreground = foreground,
        .hover_background = options.hover_background,
        .state = options.feedback,
        .index = index,
    }, options.action);
    try button.setAttribute("data-code-block-copy", "true");
    var index_buffer: [24]u8 = undefined;
    try button.setAttribute("data-code-block", try std.fmt.bufPrint(&index_buffer, "{d}", .{index}));
}

pub fn copyCodeBlock(layout: *const document.Document, clipboard: IClipboardService, selection: *ui.text_selection.Projection, button: *ui.CopyButton) void {
    if (button.index >= layout.code_blocks.len) return;
    const block = layout.code_blocks[button.index];
    clipboard.writeText(block.text) catch return;
    button.didCopy();
    if (block.content_end_row > block.content_start_row) {
        selection.flashRows(block.content_start_row, block.content_end_row - 1);
    }
}
