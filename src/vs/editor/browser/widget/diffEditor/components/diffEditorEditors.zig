// Port of the pane geometry/synchronization subset of
// `src/vs/editor/browser/widget/diffEditor/components/diffEditorEditors.ts`.
//
// Terminal adaptation: the widget owns the two real-model `Editor`/`View`
// instances directly (the terminal `Editor` bundles model, undo and view, and a
// separate editor-pane wrapper would add no behavior). This module keeps the
// portable pane math and top-line synchronization shared by the widget and its
// tests.
const std = @import("std");

const DiffWordWrap = @import("../diffEditorOptions.zig").DiffWordWrap;
const WordWrapOverride = @import("../../../../common/config/editorOptions.zig").WordWrapOverride;
const Editor = @import("../../codeEditor/codeEditorWidgetTerminal.zig").Editor;

/// _adjustOptionsForLeftHandSide/_adjustOptionsForRightHandSide: the
/// original editor never wraps when hidden; both visible editors inherit
/// the editor setting unless the diff-specific override is on or off.
pub fn applyWordWrap(original: *Editor, modified: *Editor, mode: DiffWordWrap, side_by_side: bool) void {
    const override: WordWrapOverride = switch (mode) {
        .inherit => .inherit,
        .on => .on,
        .off => .off,
    };
    if (!side_by_side) {
        original.setWordWrapOverride1(.off);
        original.setWordWrapOverride2(.off);
    } else {
        original.setWordWrapOverride1(override);
    }
    modified.setWordWrapOverride1(override);
}

/// _adjustOptionsForSubEditor plus left/right overrides. Hide-unchanged
/// suppresses sticky scroll in both editors; the original is always hidden
/// from sticky scroll and glyphs in inline mode. The modified glyph margin
/// otherwise follows the configured editor option.
pub fn applySubEditorOptions(original: anytype, modified: anytype, side_by_side: bool, hide_unchanged: bool, diff_code_lens: bool) void {
    original.applySubEditorOptionOverrides(side_by_side, if (!side_by_side or hide_unchanged) false else null, diff_code_lens);
    modified.applySubEditorOptionOverrides(null, if (hide_unchanged) false else null, diff_code_lens);
    // Terminal adaptation: the two panes share one scroll domain, so the
    // scroll-beyond viewport remainder (which is per-editor) is disabled.
    original.terminal_view_host.setScrollBeyondLastLine(false);
    modified.terminal_view_host.setScrollBeyondLastLine(false);
}

/// Upstream _updateAriaLabel. The base label remains stable when verbosity
/// changes, so no navigation tip accumulates across option updates.
pub fn updateAriaLabel(allocator: std.mem.Allocator, aria_label: []const u8, verbose: bool, help_keybinding: ?[]const u8) ![]u8 {
    if (verbose) if (help_keybinding) |key| {
        return std.fmt.allocPrint(allocator, "{s} use {s} to open the accessibility help.", .{ aria_label, key });
    };
    return allocator.dupe(u8, aria_label);
}

pub const PaneWidths = struct {
    original: usize,
    modified: usize,
    gutter: usize,
    overview: usize = 0,
    moves: usize = 0,
    toolbar: usize = 0,

    pub fn modifiedLeft(self: PaneWidths) usize {
        return self.original + self.gutter + self.moves + self.toolbar;
    }

    pub fn toolbarLeft(self: PaneWidths, side_by_side: bool) usize {
        return if (side_by_side) self.original + self.gutter + self.moves else 0;
    }
};

/// Splits the cell width into the original pane, the one-cell gutter and the
/// modified pane. Below `minimum_width` the modified pane uses the full width.
pub fn computePaneWidths(width: usize, side_by_side: bool, ratio: f64, default_ratio: f64, minimum_width: usize) PaneWidths {
    if (!side_by_side or width < minimum_width) {
        return .{ .original = 0, .modified = width, .gutter = 0 };
    }
    const gutter: usize = 1;
    const available = width -| gutter;
    // SashLayout uses the default midpoint when both minimum editor widths
    // cannot fit; otherwise the desired ratio is constrained by those widths.
    const effective_ratio = if (available <= 12 or !std.math.isFinite(ratio)) default_ratio else ratio;
    var original: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(available)) * std.math.clamp(effective_ratio, 0, 1)));
    const minimum = if (available > 12) @as(usize, 6) else 1;
    original = std.math.clamp(original, minimum, available -| minimum);
    return .{ .original = original, .modified = available - original, .gutter = gutter };
}

/// Returns the display row that keeps the secondary pane aligned with the
/// focused pane's top row.
pub fn alignedTopLine(focused_top: usize) usize {
    return @max(focused_top, 1);
}

test "diffEditorEditors: pane widths and narrow fallback" {
    const wide = computePaneWidths(80, true, 0.5, 0.5, 50);
    try std.testing.expectEqual(@as(usize, 39), wide.original);
    try std.testing.expectEqual(@as(usize, 40), wide.modified);
    try std.testing.expectEqual(@as(usize, 1), wide.gutter);
    try std.testing.expectEqual(wide.original + wide.modified + wide.gutter, 80);

    const narrow = computePaneWidths(30, true, 0.5, 0.5, 50);
    try std.testing.expectEqual(@as(usize, 0), narrow.original);
    try std.testing.expectEqual(@as(usize, 30), narrow.modified);

    // Dragging is clamped by the minimum editor width, not the default-ratio validation.
    const extreme = computePaneWidths(100, true, 0.99, 0.5, 50);
    try std.testing.expectEqual(@as(usize, 93), extreme.original);
    try std.testing.expectEqual(@as(usize, 6), extreme.modified);
    try std.testing.expectEqual(@as(usize, 5), alignedTopLine(5));
    try std.testing.expectEqual(@as(usize, 1), alignedTopLine(0));
}
