// Port of src/vs/workbench/browser/parts/editor/media/modalEditorPart.css.
// One row replaces the 32px title grid. The cell compositor shades the
// backdrop and draws the frame. CSS selectors, shadows, radii, transitions
// and browser z-index are replaced by workbench paint order.
const ui = @import("ui");

pub const base: u16 = 0x0200;
pub const Class = enum(u16) {
    modal_editor_header = base,
    modal_editor_title,
    modal_editor_action_container,
};

pub const styles = [_]ui.Style{
    .{ .position = .absolute, .height = .{ .cells = 1 }, .overflow = .hidden, .white_space = .pre },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .left = .{ .cells = 2 }, .height = .{ .cells = 1 }, .bold = true, .overflow = .hidden, .text_overflow = .ellipsis },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .width = .{ .cells = 9 }, .height = .{ .cells = 1 }, .pointer = .pointer, .white_space = .pre },
};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
