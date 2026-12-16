// Port of src/vs/editor/contrib/dropOrPasteInto/browser/postEditWidget.css.
// One cell fits the insert icon. Subcell padding, border, radius, shadow
// and margins are omitted. Mouse enter and leave apply the hover class.
const ui = @import("ui");
const editor_theme = @import("../../../common/editorTheme.zig");
const IColorTheme = @import("../../../../platform/theme/common/themeService.zig").IColorTheme;

pub const base: u16 = 0x0290;
pub const Class = enum(u16) { post_edit_widget = base, hover };

pub const Colors = struct {
    foreground: ui.Color = .{ .r = 255, .g = 255, .b = 255 },
    background: ui.Color = .{ .r = 14, .g = 99, .b = 156 },
    hover: ui.Color = .{ .r = 17, .g = 119, .b = 187 },
};

pub fn resolveTheme(theme: ?IColorTheme) Colors {
    return .{
        .foreground = editor_theme.resolveColor(theme, "button.foreground", .{ 255, 255, 255 }),
        .background = editor_theme.resolveColor(theme, "button.background", .{ 14, 99, 156 }),
        .hover = editor_theme.resolveColor(theme, "button.hoverBackground", .{ 17, 119, 187 }),
    };
}

fn styles(colors: Colors) [2]ui.Style {
    return .{
        .{ .color = colors.foreground, .background = colors.background, .pointer = .pointer, .white_space = .pre, .overflow = .hidden },
        .{ .background = colors.hover },
    };
}
const defaults = styles(.{});
pub const sheet = ui.css.Sheet{ .base = base, .styles = &defaults };

pub fn registerTheme(doc: *ui.Document, colors: Colors) !void {
    const themed = styles(colors);
    _ = try doc.registerSheet(.{ .base = base, .styles = &themed });
}
