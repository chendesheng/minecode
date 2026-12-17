// Port of src/vs/workbench/browser/parts/views/media/views.css.
// The filter occupies one terminal row over the pane. Cell widths reserve
// a label and trailing controls instead of CSS pixel heights and margins.
// The badge uses one cell of padding, without subcell rounding or border.
// Checked actions use active option colors and bold in place of the
// one-pixel border. Reverse video represents the keyboard focus outline.
// The upstream 400px small breakpoint corresponds to 50 eight-pixel cells.
const ui = @import("ui");

pub const base: u16 = 0x02a0;
pub const Class = enum(u16) { viewpane_filter = base, label, input, controls, badge, action_label, checked, focused };
pub const indent = 9;
pub const small_width = 50;

pub const styles = [_]ui.Style{
    .{ .position = .absolute, .display = .flex, .align_items = .center, .height = .{ .cells = 1 }, .overflow = .hidden },
    .{ .position = .absolute, .left = .{ .cells = 1 }, .width = .{ .cells = indent - 1 }, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .white_space = .pre },
    .{ .position = .absolute, .left = .{ .cells = indent }, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .overflow = .hidden },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .white_space = .pre, .dim = true },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .white_space = .pre, .padding = .{ .left = 1, .right = 1 } },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .width = .{ .cells = 3 }, .padding = .{ .left = 1, .right = 1 }, .pointer = .pointer },
    .{ .bold = true },
    .{ .reverse = true },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
