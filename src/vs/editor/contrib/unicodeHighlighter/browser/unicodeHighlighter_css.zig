// Port of src/vs/editor/contrib/unicodeHighlighter/browser/unicodeHighlighter.css.
// An underline projects the border onto terminal text. Box sizing is omitted.
const ui = @import("ui");
const colors = @import("../../../common/core/editorColorRegistry.zig");
pub const class_name = "unicode-highlight";
pub const background = colors.editorUnicodeHighlightBackground;
pub const fallback = [3]u8{ 95, 70, 20 };
pub fn applyBorder(style: *ui.style.PaintStyle) void {
    style.underline = true;
}
