// Port of the Test Explorer row rules in
// src/vs/workbench/contrib/testing/browser/media/testing.css.
// Absolute cell widths replace flex sizing and pixel margins. The renderer
// selects the action bar for hover/focus. No opacity animation or transforms.
const ui = @import("ui");
pub const base: u16 = 0x0340;
pub const Class = enum(u16) { label = base, action_label, test_label_description, indent_guide };
pub const guide_left = 2;
pub const action_width = 3;
pub const styles = [_]ui.Style{
    .{ .position = .absolute, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .white_space = .nowrap, .overflow = .hidden, .text_overflow = .ellipsis, .pointer = .pointer },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .width = .{ .cells = action_width }, .white_space = .pre, .overflow = .hidden, .pointer = .pointer },
    .{ .dim = true },
    .{ .dim = true, .pointer_events = .none },
};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
