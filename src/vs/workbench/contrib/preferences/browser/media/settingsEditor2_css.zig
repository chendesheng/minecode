// Port of the row typography in
// `src/vs/workbench/contrib/preferences/browser/media/settingsEditor2.css`.
// Terminal bold represents weight 600. Pixel metrics, opacity, transitions
// and browser selection are omitted; the row delegate wraps text in cells.
const ui = @import("ui");

pub const base: u16 = 0x01f0;
pub const Class = enum(u16) {
    settings_group_title_label = base,
    setting_item_label,
    setting_item_description,
};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &.{
    .{ .bold = true, .overflow = .hidden },
    .{ .bold = true },
    .{ .white_space = .pre },
} };
