// Port of the portable enums and tab decision from
// `src/vs/editor/contrib/inlineCompletions/browser/view/inlineEdits/inlineEditsViewInterface.ts`.
//
// The browser view kinds are DOM presentation choices; the terminal records the
// same kind values for telemetry and tests but only paints the inline layout.
const std = @import("std");
const Range = @import("../../../../../common/core/range.zig").Range;
const Position = @import("../../../../../common/core/position.zig").Position;

pub const InlineCompletionViewKind = enum {
    ghost_text,
    custom,
    side_by_side,
    deletion,
    insertion_inline,
    insertion_multi_line,
    word_replacements,
    line_replacement,
    collapsed,
    jump_to,
};

pub const InlineEditTabAction = enum {
    jump,
    accept,
    inactive,
};

/// Tab accepts an edit under the cursor and jumps to an edit elsewhere.
pub fn tabAction(range: Range, cursor: Position) InlineEditTabAction {
    return if (range.containsPosition(&cursor)) .accept else .jump;
}

/// Presentation metrics recorded for an inline completion/edit view. The
/// terminal uses the long-distance fields for its line-aware hint and keeps
/// the rest for telemetry parity.
pub const InlineCompletionViewData = struct {
    cursor_column_distance: usize = 0,
    cursor_line_distance: usize = 0,
    line_count_original: usize = 0,
    line_count_modified: usize = 0,
    character_count_original: usize = 0,
    character_count_modified: usize = 0,
    disjoint_replacements: usize = 0,
    same_shape_replacements: bool = false,
    long_distance_hint_visible: bool = false,
    long_distance_hint_distance: ?usize = null,
    is_for_another_document: bool = false,

    pub fn setLongDistance(self: *InlineCompletionViewData, line_number: usize, inline_edit_line_number: usize) void {
        self.long_distance_hint_visible = true;
        self.long_distance_hint_distance = if (inline_edit_line_number > line_number)
            inline_edit_line_number - line_number
        else
            line_number - inline_edit_line_number;
    }
};

test "inline edit tab action jumps outside the target and accepts inside" {
    const range = Range.init(2, 3, 2, 8);
    try std.testing.expectEqual(InlineEditTabAction.accept, tabAction(range, Position.init(2, 3)));
    try std.testing.expectEqual(InlineEditTabAction.accept, tabAction(range, Position.init(2, 7)));
    try std.testing.expectEqual(InlineEditTabAction.jump, tabAction(range, Position.init(1, 1)));
    try std.testing.expectEqual(InlineEditTabAction.jump, tabAction(range, Position.init(2, 9)));
}

test "inline completion view data records line distance" {
    var data = InlineCompletionViewData{};
    try std.testing.expect(!data.long_distance_hint_visible);
    data.setLongDistance(3, 9);
    try std.testing.expect(data.long_distance_hint_visible);
    try std.testing.expectEqual(@as(?usize, 6), data.long_distance_hint_distance);
    data.setLongDistance(9, 3);
    try std.testing.expectEqual(@as(?usize, 6), data.long_distance_hint_distance);
}
