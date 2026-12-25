const std = @import("std");
const ui = @import("ui");

const ScrollView = ui.ScrollView;

test "scrollbar: reserves a column only on overflow" {
    const testing = std.testing;

    try testing.expectEqual(@as(usize, 20), ScrollView.contentWidth(20, 8, 8));
    try testing.expectEqual(@as(usize, 19), ScrollView.contentWidth(20, 8, 9));
    // A view narrower than the bar keeps its width and paints no bar.
    try testing.expectEqual(@as(usize, 1), ScrollView.contentWidth(1, 8, 9));

    try testing.expectEqual(@as(usize, 30), ScrollView.optimalWidth(30, 8, 8));
    const overflow_width = ScrollView.optimalWidth(30, 8, 9);
    try testing.expect(overflow_width > 30);
    try testing.expect(ScrollView.contentWidth(overflow_width, 8, 9) >= 30);
}
