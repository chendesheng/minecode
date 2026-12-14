// Port of src/vs/editor/contrib/unicodeHighlighter/browser/bannerController.css.
// Fixed cells replace CSS selectors, pixels, radii, transitions and opacity.
const ui = @import("ui");
pub const base: u16 = 0x257;
pub const Class = enum(u16) { editor_banner = base, action };
pub const styles = [_]ui.Style{ .{ .display = .flex, .flex_direction = .row, .background = .{ .r = 41, .g = 75, .b = 108 }, .white_space = .nowrap, .overflow = .hidden }, .{ .pointer = .pointer, .color = .{ .r = 222, .g = 236, .b = 255 } } };
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
