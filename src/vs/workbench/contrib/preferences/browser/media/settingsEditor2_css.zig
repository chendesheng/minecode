// Port of the search actions, row backgrounds and typography in
// `src/vs/workbench/contrib/preferences/browser/media/settingsEditor2.css`.
// Section headings use the header foreground and bottom padding in place of a larger font.
// Terminal bold represents weight 600. Pixel metrics, opacity, transitions
// and browser selection are omitted; the row delegate wraps text in cells.
// The search action bar uses centered single-row cell targets for padded icons.
const ui = @import("ui");

pub const base: u16 = 0x01f0;
pub const Class = enum(u16) {
    settings_group_title_label = base,
    setting_item_label,
    setting_item_description,
    settings_row_inner_container,
    setting_item_modified_indicator,
    search_action_label,
    clear_search_filters,
};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &.{
    .{ .bold = true, .overflow = .hidden },
    .{ .bold = true },
    .{ .white_space = .pre },
    .{ .position = .absolute },
    .{ .position = .absolute, .left = .{ .cells = 0 }, .top = .{ .cells = 0 }, .width = .{ .cells = 0 }, .border = .{ .left = 1 } },
    .{ .position = .absolute, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .text_align = .center, .white_space = .pre, .overflow = .hidden },
    .{ .pointer = .pointer, .underline = true },
} };
