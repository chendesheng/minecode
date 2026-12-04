// Port of `src/vs/base/browser/ui/scrollbar/horizontalScrollbar.ts`.
// Terminal adaptation: one cell high, one-column minimum slider, no arrows.
// The editor's viewport already excludes the opposite scrollbar, so it is
// not subtracted a second time. DOM painting is supplied by EditorScrollbar.

const ScrollbarState = @import("scrollbarState.zig").ScrollbarState;

pub const HorizontalScrollbar = struct {
    drag: ?DragState = null,
    hovered: bool = false,

    const DragState = struct {
        start_column: usize,
        initial_state: ScrollbarState,
    };

    pub fn state(width: usize, scroll_width: usize, scroll_left: usize) ScrollbarState {
        return ScrollbarState.initWithMinimumSliderSize(
            0,
            1,
            0,
            @floatFromInt(width),
            @floatFromInt(scroll_width),
            @floatFromInt(scroll_left),
            1,
        );
    }

    /// AbstractScrollbar pointer-down: track clicks center the slider (or
    /// page it when configured), then subsequent pointer motion drags it.
    pub fn beginDrag(self: *HorizontalScrollbar, initial: ScrollbarState, column: usize, scroll_by_page: bool) ?f64 {
        if (!initial.isNeeded()) return null;
        const x: f64 = @floatFromInt(column);
        const in_thumb = x >= initial.getSliderPosition() and x < initial.getSliderPosition() + initial.getSliderSize();
        var next = initial;
        if (!in_thumb) {
            const desired = if (scroll_by_page)
                initial.getDesiredScrollPositionFromOffsetPaged(x)
            else
                initial.getDesiredScrollPositionFromOffset(x + 0.5);
            const max = initial._scrollSize - initial._visibleSize;
            _ = next.setScrollPosition(@min(max, @max(0, desired)));
        }
        self.drag = .{ .start_column = column, .initial_state = next };
        return next.getScrollPosition();
    }

    pub fn dragTo(self: *const HorizontalScrollbar, column: usize) ?f64 {
        const drag = self.drag orelse return null;
        const delta = @as(f64, @floatFromInt(column)) - @as(f64, @floatFromInt(drag.start_column));
        return drag.initial_state.getDesiredScrollPositionFromDelta(delta);
    }
};

test "horizontal scrollbar: track and slider use scroll width and left offset" {
    const testing = @import("std").testing;
    var bar: HorizontalScrollbar = .{};
    const initial = HorizontalScrollbar.state(20, 80, 0);
    try testing.expect(initial.isNeeded());
    try testing.expectEqual(@as(f64, 5), initial.getSliderSize());
    try testing.expectEqual(@as(f64, 0), bar.beginDrag(initial, 2, false).?);
    try testing.expectEqual(@as(f64, 60), bar.dragTo(17).?);
    try testing.expectEqual(@as(f64, 60), bar.beginDrag(initial, 19, false).?);
    try testing.expectEqual(@as(f64, 20), bar.beginDrag(initial, 19, true).?);
    try testing.expect(!HorizontalScrollbar.state(20, 20, 0).isNeeded());
}
