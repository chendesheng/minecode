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

test "inline edit tab action jumps outside the target and accepts inside" {
    const range = Range.init(2, 3, 2, 8);
    try std.testing.expectEqual(InlineEditTabAction.accept, tabAction(range, Position.init(2, 3)));
    try std.testing.expectEqual(InlineEditTabAction.accept, tabAction(range, Position.init(2, 7)));
    try std.testing.expectEqual(InlineEditTabAction.jump, tabAction(range, Position.init(1, 1)));
    try std.testing.expectEqual(InlineEditTabAction.jump, tabAction(range, Position.init(2, 9)));
}
