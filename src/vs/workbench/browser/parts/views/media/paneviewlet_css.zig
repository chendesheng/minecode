// Cell layout of paneview.css and paneviewlet.css from the pinned VS Code tree.
const ui = @import("ui");

pub const base: u16 = 0x0270;
pub const Class = enum(u16) { pane_header = base, twisty, title, actions, action_item, action_icon, action_name };

pub const styles = [_]ui.Style{
    .{ .display = .flex, .align_items = .center, .width = .{ .percent = 100 }, .height = .{ .cells = 1 }, .overflow = .hidden },
    .{ .padding = .{ .left = 1 }, .flex_shrink = 0 },
    .{ .padding = .{ .left = 1, .right = 1 }, .flex_grow = 1, .flex_basis = .{ .cells = 3 }, .min_width = .{ .cells = 3 }, .overflow = .hidden, .text_overflow = .ellipsis, .white_space = .nowrap, .bold = true },
    .{ .display = .flex, .height = .{ .percent = 100 }, .align_items = .center, .padding = .{ .right = 1 } },
    .{ .display = .flex, .height = .{ .percent = 100 }, .align_items = .center, .justify_content = .center, .flex_shrink = 0, .padding = .{ .left = 1, .right = 1 } },
    .{ .flex_shrink = 0, .white_space = .pre },
    .{ .padding = .{ .left = 1 }, .white_space = .nowrap, .overflow = .hidden, .text_overflow = .ellipsis },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
