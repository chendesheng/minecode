//! Registry for the hand-ported VSCode CSS files.
//!
//! Each `*_css.zig` file owns a disjoint `u16` class-ID range and an
//! array-backed `Sheet`. The document stores the styles; nodes only hold the
//! integer class IDs. There is no generator: new ports pick a free block and
//! are registered here.

const std = @import("std");
const ui = @import("ui");

const block_decorations_css = @import("viewParts/blockDecorations/blockDecorations_css.zig");
const view_lines_css = @import("viewParts/viewLines/viewLines_css.zig");
const overlay_widgets_css = @import("viewParts/overlayWidgets/overlayWidgets_css.zig");
const keybinding_label = @import("../../base/browser/ui/keybindingLabel/keybindingLabel_css.zig");
const sash_css = @import("../../base/browser/ui/sash/sash_css.zig");
// Core view parts (the margin) paint folding decorations, so this sheet stays
// with the core registry; the other contribution sheets live in
// `editor/contrib/editorContribCss.zig`.
const folding_css = @import("./viewParts/margin/folding_css.zig");
pub const diff_editor = @import("widget/diffEditor/style_css.zig");
pub const accessible_diff_viewer = @import("widget/diffEditor/components/accessibleDiffViewer_css.zig");
pub const multi_diff_editor = @import("widget/multiDiffEditor/style_css.zig");
pub const hover_widget = @import("../../base/browser/ui/hover/hoverWidget_css.zig");
pub const code_editor = @import("widget/codeEditor/editor_css.zig");
pub const markdown = @import("../common/markdown/markdown_css.zig");

pub const block_decorations = block_decorations_css;
pub const view_lines = view_lines_css;
pub const overlay_widgets = overlay_widgets_css;
pub const folding = folding_css;

/// Registers every ported sheet. Safe to call once per document; `Document.clear`
/// keeps the stylesheet. Re-registering a themed sheet would overwrite its own
/// range in place.
pub fn register(doc: *ui.Document) !void {
    _ = try doc.registerSheet(block_decorations_css.sheet);
    _ = try doc.registerSheet(view_lines_css.sheet);
    _ = try doc.registerSheet(overlay_widgets_css.sheet);
    _ = try doc.registerSheet(folding_css.sheet);
    _ = try doc.registerSheet(sash_css.sheet);
    _ = try doc.registerSheet(keybinding_label.sheet);
    _ = try doc.registerSheet(code_editor.sheet);
    _ = try doc.registerSheet(diff_editor.sheet);
    _ = try doc.registerSheet(accessible_diff_viewer.sheet);
    _ = try doc.registerSheet(multi_diff_editor.sheet);
    _ = try doc.registerSheet(hover_widget.sheet);
    _ = try doc.registerSheet(markdown.sheet);
    if (doc.viewport.mode == .gui) {
        try registerGuiFont(doc, .monospace, 14.0);
        try registerGuiHover(doc);
    }
}

/// Applies the active monospace font to `.monaco-editor` in GUI mode so code
/// editors keep monospace typography while workbench chrome uses `.system_ui`.
pub fn registerGuiFont(doc: *ui.Document, family: ui.FontFamilyId, size_px: f32) !void {
    const styles = [_]ui.Style{
        .{ .position = .relative, .overflow = .visible, .font_family = family, .font_size = size_px },
        .{ .position = .relative, .overflow = .hidden },
    };
    _ = try doc.registerSheet(.{ .base = code_editor.base, .styles = &styles });
}

fn registerGuiHover(doc: *ui.Document) !void {
    const styles = [_]ui.Style{
        .{
            .position = .absolute,
            .overflow = .hidden,
            .pointer = .default,
            .user_select = .text,
            .border_radius = ui.CornerRadiiDecl.all(6.0),
            .box_shadow = .{ .offset_y = 4.0, .blur_radius = 12.0, .color = .{ .r = 0, .g = 0, .b = 0, .a = 110 } },
        },
        .{ .position = .absolute, .overflow = .hidden },
        .{ .display = .none },
    };
    _ = try doc.registerSheet(.{ .base = hover_widget.base, .styles = &styles });
}

test "editor css: sheets register into disjoint class ranges" {
    const allocator = std.testing.allocator;
    var doc = try ui.Document.init(allocator, .{ .cols = 20, .rows = 4 });
    defer doc.deinit();

    try register(&doc);

    const block = doc.classStyle(@backingInt(block_decorations_css.Class.block_decorations_block)).?;
    try std.testing.expectEqual(ui.Position.absolute, block.position.?);

    const container = doc.classStyle(@backingInt(block_decorations_css.Class.block_decorations_container)).?;
    try std.testing.expectEqual(ui.Position.absolute, container.position.?);

    const lines = doc.classStyle(@backingInt(view_lines_css.Class.view_lines)).?;
    try std.testing.expectEqual(ui.WhiteSpace.nowrap, lines.white_space.?);

    const wrapped_pre = doc.classStyle(@backingInt(markdown.Class.markdown_word_wrap_pre)).?;
    try std.testing.expectEqual(ui.WhiteSpace.pre_wrap, wrapped_pre.white_space.?);

    const line = doc.classStyle(@backingInt(view_lines_css.Class.view_line)).?;
    try std.testing.expectEqual(ui.Position.absolute, line.position.?);

    const overlays = doc.classStyle(@backingInt(overlay_widgets_css.Class.overlay_widgets)).?;
    try std.testing.expectEqual(ui.Position.absolute, overlays.position.?);

    const key = doc.classStyle(@backingInt(keybinding_label.Class.monaco_keybinding_key)).?;
    try std.testing.expectEqual(ui.TextAlign.center, key.text_align.?);

    const vertical_sash = doc.classStyle(@backingInt(sash_css.Class.vertical)).?;
    try std.testing.expectEqual(ui.Pointer.ew_resize, vertical_sash.pointer.?);
    const horizontal_sash = doc.classStyle(@backingInt(sash_css.Class.horizontal)).?;
    try std.testing.expectEqual(ui.Pointer.ns_resize, horizontal_sash.pointer.?);

    const fold_icon = doc.classStyle(@backingInt(folding_css.Class.codicon_folding)).?;
    try std.testing.expectEqual(ui.Visibility.hidden, fold_icon.visibility.?);

    const disclosure = doc.classStyle(@backingInt(diff_editor.Class.diff_hidden_lines)).?;
    try std.testing.expectEqual(ui.Display.flex, disclosure.display.?);
    try std.testing.expectEqual(ui.Pointer.pointer, doc.classStyle(@backingInt(diff_editor.Class.bottom)).?.pointer.?);
    try std.testing.expectEqual(ui.Pointer.pointer, doc.classStyle(@backingInt(diff_editor.Class.fold_unchanged)).?.pointer.?);
    try std.testing.expectEqual(ui.style.BackgroundPattern.diagonal, doc.classStyle(@backingInt(diff_editor.Class.diagonal_fill)).?.background_pattern.?);

    try std.testing.expectEqual(ui.Display.flex, doc.classStyle(@backingInt(multi_diff_editor.Class.header_content)).?.display.?);

    const review = accessible_diff_viewer.Class;
    try std.testing.expectEqual(ui.TextAlign.right, doc.classStyle(@backingInt(review.diff_review_line_number)).?.text_align.?);
    try std.testing.expectEqual(ui.WhiteSpace.pre, doc.classStyle(@backingInt(review.diff_review_row)).?.white_space.?);

    // Ranges are disjoint.
    try std.testing.expect(block_decorations_css.base < view_lines_css.base);
    try std.testing.expect(view_lines_css.base < overlay_widgets_css.base);
    try std.testing.expect(overlay_widgets_css.base < sash_css.base);
    try std.testing.expect(sash_css.base < folding_css.base);
}
