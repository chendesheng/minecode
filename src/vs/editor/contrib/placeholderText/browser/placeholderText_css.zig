// Port of src/vs/editor/contrib/placeholderText/browser/placeholderText.css.
// Fixed cells replace CSS selectors, pixels, radii, transitions and opacity.
const ui = @import("ui");
pub const base: u16 = 0x250;
pub const Class = enum(u16) {
    editorPlaceholder = base,
};
pub const styles = [_]ui.Style{.{ .overflow = .hidden, .white_space = .nowrap, .color = .{ .r = 135, .g = 135, .b = 135 } }};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
