// Port of src/vs/editor/contrib/floatingMenu/browser/floatingMenu.css.
// Fixed cells replace CSS selectors, pixels, radii, transitions and opacity.
const ui = @import("ui");
pub const base: u16 = 0x253;
pub const Class = enum(u16) { floating_menu_overlay_widget = base, action_label, primary, single_button };
pub const styles = [_]ui.Style{ .{ .display = .flex, .flex_direction = .row, .background = .{ .r = 37, .g = 37, .b = 38 }, .overflow = .hidden }, .{ .white_space = .nowrap, .pointer = .pointer }, .{ .color = .{ .r = 255, .g = 255, .b = 255 }, .background = .{ .r = 14, .g = 99, .b = 156 } }, .{ .height = .{ .cells = 1 } } };
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
