//! Cell-grid geometry helpers shared by workbench parts.
//!
//! Layout rects are fractional; hit testing snaps them to whole terminal cells
//! exactly like the renderer so a click on a painted cell is inside its rect.

const ui = @import("ui");

/// Whether the cell at (`x`, `y`) lies inside `rect` after cell snapping.
pub fn contains(rect: ui.Rect, x: usize, y: usize) bool {
    const left = ui.cell.snap(rect.x);
    const top = ui.cell.snap(rect.y);
    return x >= left and x - left < ui.cell.snap(rect.w) and y >= top and y - top < ui.cell.snap(rect.h);
}
