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

test "scrollbar: paints a track and thumb in the reserved column" {
    const testing = std.testing;
    var grid = try ui.CellGrid.init(testing.allocator, 20, 8);
    defer grid.deinit();

    const track = ui.Color{ .r = 10, .g = 11, .b = 12 };
    const thumb = ui.Color{ .r = 40, .g = 41, .b = 42 };
    ScrollView.paintBar(&grid, .{ .x = 0, .y = 0, .w = 20, .h = 8 }, 30, 0, .{ .track = track, .thumb = thumb });

    try testing.expectEqual(ui.cell.packColor(thumb), grid.bg[grid.index(19, 0)]);
    try testing.expectEqual(ui.cell.packColor(track), grid.bg[grid.index(19, 7)]);
    // The reserved column is the only painted column.
    try testing.expectEqual(ui.cell.packColor(track), grid.bg[grid.index(19, 3)]);
    try testing.expect(grid.bg[grid.index(18, 0)] != ui.cell.packColor(track));
}
