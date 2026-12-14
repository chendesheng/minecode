// Port of src/vs/editor/contrib/colorPicker/browser/colorPicker.css.
// Fixed cells replace CSS selectors, pixels, radii, transitions and opacity.
const ui = @import("ui");
pub const base: u16 = 0x260;
pub const Class = enum(u16) { colorpicker_widget = base, colorpicker_header, picked_color, original_color, close_button, colorpicker_body, saturation_box, strip, insert_button };
pub const styles = [_]ui.Style{ .{ .background = .{ .r = 37, .g = 37, .b = 38 }, .overflow = .hidden }, .{ .display = .flex, .flex_direction = .row, .height = .{ .cells = 1 } }, .{ .width = .{ .cells = 30 }, .white_space = .nowrap, .overflow = .hidden, .pointer = .pointer }, .{ .width = .{ .cells = 4 }, .pointer = .pointer }, .{ .pointer = .pointer }, .{ .display = .flex, .flex_direction = .row, .height = .{ .cells = 1 } }, .{ .width = .{ .cells = 1 }, .height = .{ .cells = 1 }, .pointer = .pointer }, .{ .width = .{ .cells = 2 }, .height = .{ .cells = 1 }, .pointer = .pointer }, .{ .color = .{ .r = 255, .g = 255, .b = 255 }, .background = .{ .r = 14, .g = 99, .b = 156 }, .pointer = .pointer, .height = .{ .cells = 1 } } };
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
