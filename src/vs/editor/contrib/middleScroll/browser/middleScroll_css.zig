// Port of src/vs/editor/contrib/middleScroll/browser/middleScroll.css.
// Fixed cells replace CSS selectors, pixels, radii, transitions and opacity.
const ui = @import("ui");
pub const base: u16 = 0x251;
pub const Class = enum(u16) {
    scroll_editor_on_middle_click_dot = base,
};
pub const styles = [_]ui.Style{.{ .z_index = 1, .color = .{ .r = 226, .g = 226, .b = 226 } }};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
