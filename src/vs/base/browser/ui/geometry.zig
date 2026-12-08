//! Cell-grid geometry helpers shared by workbench parts.
//!
//! Layout rects are fractional; hit testing snaps them to whole terminal cells
//! exactly like the renderer so a click on a painted cell is inside its rect.

const ui = @import("ui");

/// Whether the cell at (`x`, `y`) lies inside `rect` after cell snapping.
pub fn contains(rect: ui.Rect, x: usize, y: usize) bool {
    const left = rect.x.snap();
    const top = rect.y.snap();
    const right = rect.right().snap();
    const bottom = rect.bottom().snap();
    return x >= left and x < right and y >= top and y < bottom;
}
