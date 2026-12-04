// Compatibility re-export of the folding control styles.
//
// The terminal margin paints the folding controls, so the ported `folding.css`
// sheet lives with the margin view in
// `editor/browser/viewParts/margin/folding_css.zig`. This upstream path stays
// importable for the folding contribution's tests.
pub const Class = @import("../../../browser/viewParts/margin/folding_css.zig").Class;
pub const base = @import("../../../browser/viewParts/margin/folding_css.zig").base;
pub const styles = @import("../../../browser/viewParts/margin/folding_css.zig").styles;
pub const sheet = @import("../../../browser/viewParts/margin/folding_css.zig").sheet;
pub const hoverStyle = @import("../../../browser/viewParts/margin/folding_css.zig").hoverStyle;
