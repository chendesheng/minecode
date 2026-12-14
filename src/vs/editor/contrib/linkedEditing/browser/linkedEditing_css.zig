// Port of src/vs/editor/contrib/linkedEditing/browser/linkedEditing.css.
// Line decorations use their source class name. A cell is the smallest
// background that can be painted in place of a one-pixel minimum width.
const ui = @import("ui");
const Color = @import("../../../../base/common/color.zig").Color;
pub const class_name = "linked-editing-decoration";
pub const background = "editor.linkedEditingBackground";
pub const fallback = Color{ .r = 255, .g = 0, .b = 0, .a = 0.3 };
pub fn applyPaint(style: *ui.style.PaintStyle, classes: []const u8, theme: ?@import("../../../../platform/theme/common/themeService.zig").IColorTheme, base: ui.Color) void {
    var tokens = @import("std").mem.tokenizeScalar(u8, classes, ' ');
    while (tokens.next()) |name| {
        if (!@import("std").mem.eql(u8, name, class_name)) continue;
        const raw = if (theme) |t| t.getRawColor(background) orelse fallback else fallback;
        const bg = style.background orelse base;
        const blended = raw.makeOpaque(.{ .r = bg.r, .g = bg.g, .b = bg.b, .a = 1 });
        style.background = .{ .r = blended.r, .g = blended.g, .b = blended.b };
        break;
    }
}
