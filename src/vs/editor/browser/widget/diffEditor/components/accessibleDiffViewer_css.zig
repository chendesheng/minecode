// Port of `src/vs/editor/browser/widget/diffEditor/components/accessibleDiffViewer.css`.
// A clipped window of positioned cell rows replaces the CSS table. Cell
// spacing and +/- replace pixel metrics and icon fonts. Selectors, shadow,
// browser text selection and subpixel alignment have no terminal equivalent.
const ui = @import("ui");
const theme = @import("../../../../common/editorTheme.zig");
const IColorTheme = @import("../../../../../platform/theme/common/themeService.zig").IColorTheme;

pub const base: u16 = 0x0210;
pub const Class = enum(u16) {
    diff_review = base,
    diff_review_row,
    diff_review_summary,
    diff_review_line_number,
    diff_review_spacer,
    diff_review_actions,
    action_label,
};

fn styles(colors: ?IColorTheme) [7]ui.Style {
    return .{
        .{ .position = .absolute, .z_index = 99, .overflow = .hidden, .background = theme.resolveBackground(colors) },
        .{ .position = .absolute, .left = .{ .cells = 0 }, .width = .{ .percent = 100 }, .height = .{ .cells = 1 }, .white_space = .pre, .overflow = .hidden },
        .{ .padding = .{ .left = 1 } },
        .{ .position = .absolute, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .text_align = .right, .color = theme.resolveColor(colors, "editorLineNumber.foreground", .{ 133, 133, 133 }) },
        .{ .position = .absolute, .top = .{ .cells = 0 }, .width = .{ .cells = 1 }, .height = .{ .cells = 1 } },
        .{ .position = .absolute, .top = .{ .cells = 0 }, .width = .{ .cells = 3 }, .height = .{ .cells = 1 }, .z_index = 100, .pointer = .pointer },
        .{ .background = theme.resolveColorOr(colors, "editorActionList.background", theme.resolveBackground(colors)) },
    };
}
const defaults = styles(null);
pub const sheet = ui.css.Sheet{ .base = base, .styles = &defaults };

pub fn registerTheme(doc: *ui.Document, colors: ?IColorTheme) !void {
    const themed = styles(colors);
    _ = try doc.registerSheet(.{ .base = base, .styles = &themed });
}
