// Compatibility re-export of the folding view projection.
//
// The terminal paints folding controls from the view (the margin, view and
// view host), so the projection lives with those view parts in
// `editor/browser/viewParts/margin/foldingDecorations.zig`. This upstream path
// stays importable for the folding contribution and its tests.
pub const FoldingDecorationProvider = @import("../../../browser/viewParts/margin/foldingDecorations.zig").FoldingDecorationProvider;
pub const FoldingDecorationOption = @import("../../../browser/viewParts/margin/foldingDecorations.zig").FoldingDecorationOption;
pub const FoldIcon = @import("../../../browser/viewParts/margin/foldingDecorations.zig").FoldIcon;
pub const ShowFoldingControls = @import("../../../browser/viewParts/margin/foldingDecorations.zig").ShowFoldingControls;
