// Port of src/vs/editor/contrib/dnd/browser/dnd.css.
// Fixed cells replace CSS selectors, pixels, radii, transitions and opacity.
const ui = @import("ui");
pub const base: u16 = 0x252;
pub const Class = enum(u16) {
    dnd_target = base,
};
pub const styles = [_]ui.Style{.{ .color = .{ .r = 174, .g = 175, .b = 173 } }};
pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
