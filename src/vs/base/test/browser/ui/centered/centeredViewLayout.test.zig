// Port of `src/vs/base/test/browser/ui/centered/centeredViewLayout.test.ts`.
//
// The upstream fixture wraps a GridView. The terminal layout consumes cell
// geometry and a view callback, so the fake view below records the rectangle
// passed through `CenteredViewLayout`; the distinct cases (margin ratios and
// fixed width) remain the upstream cases.

const std = @import("std");
const ui = @import("ui");
const centered = @import("../../../../browser/ui/centered/centeredViewLayout.zig");

const CenteredViewLayout = centered.CenteredViewLayout;
const View = centered.View;

const FakeView = struct {
    minimum_width: usize,
    maximum_width: usize = std.math.maxInt(usize),
    last_width: usize = 0,
    last_height: f64 = 0,
    last_top: f64 = 0,
    last_left: f64 = 0,

    fn layout(context: *anyopaque, width: usize, height: f64, top: f64, left: f64) void {
        const self: *FakeView = @ptrCast(@alignCast(context));
        self.last_width = width;
        self.last_height = height;
        self.last_top = top;
        self.last_left = left;
    }

    fn getMinimumWidth(context: *anyopaque) usize {
        const self: *FakeView = @ptrCast(@alignCast(context));
        return self.minimum_width;
    }

    fn getMaximumWidth(context: *anyopaque) usize {
        const self: *FakeView = @ptrCast(@alignCast(context));
        return self.maximum_width;
    }

    fn interface(self: *FakeView) View {
        return .{
            .context = self,
            .get_minimum_width = getMinimumWidth,
            .get_maximum_width = getMaximumWidth,
            .layout = layout,
        };
    }
};

fn expectSizes(layout: *const CenteredViewLayout, expected: [3]usize) !void {
    const split = &(layout.split_view orelse return error.TestUnexpectedResult);
    for (expected, 0..) |size, index| {
        try std.testing.expectEqual(size, split.getViewSize(index).?);
    }
}

test "CenteredViewLayout: activation preserves embedded grid geometry" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |fixed_width| {
        var view = FakeView{ .minimum_width = 440 };
        var layout = CenteredViewLayout.init(allocator, view.interface(), null);
        defer layout.deinit();

        try layout.layout(2400, 70, 0, 0);
        try layout.setFixedWidth(fixed_width);
        try std.testing.expectEqual(@as(usize, 2400), view.last_width);
        try std.testing.expectEqual(@as(f64, 0), view.last_left);
        try std.testing.expectEqual(@as(f64, 70), view.last_height);

        try layout.activate(true);
        try std.testing.expect(layout.isActive());
        try std.testing.expectEqual(if (fixed_width) @as(usize, 900) else 1484, view.last_width);
        try std.testing.expectEqual(if (fixed_width) @as(f64, 750) else 458, view.last_left);
        try std.testing.expectEqual(@as(f64, 70), view.last_height);
        try std.testing.expectEqual(@as(usize, 448), layout.minimumWidth());
        try std.testing.expectEqual(std.math.maxInt(usize), layout.maximumWidth());

        const split = &layout.split_view.?;
        try std.testing.expectEqual(@as(usize, 2400), split.size);
        try std.testing.expectEqual(@as(usize, 2400), (split.getViewSize(0).? + split.getViewSize(1).? + split.getViewSize(2).?));

        try layout.activate(false);
        try std.testing.expect(!layout.isActive());
        try std.testing.expectEqual(@as(usize, 2400), view.last_width);
        try std.testing.expectEqual(@as(f64, 0), view.last_left);
    }
}

test "CenteredViewLayout: sash drags resize the centered margins and persist state" {
    const allocator = std.testing.allocator;
    var view = FakeView{ .minimum_width = 20 };
    var layout = CenteredViewLayout.init(allocator, view.interface(), null);
    defer layout.deinit();

    try layout.layout(100, 20, 0, 0);
    try layout.activate(true);
    try expectSizes(&layout, .{ 19, 62, 19 });

    // CenteredViewLayout uses `inverseAltBehavior`: a normal drag keeps the
    // center view centered by resizing both margins symmetrically.
    try layout.beginSashDrag(.left, 100, false);
    try layout.updateSashDrag(105, false);
    try layout.endSashDrag();
    try expectSizes(&layout, .{ 24, 52, 24 });
    try std.testing.expectEqual(@as(usize, 52), layout.state.target_width);
    try std.testing.expectApproxEqAbs(@as(f64, 0.24), layout.state.left_margin_ratio, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.24), layout.state.right_margin_ratio, 1e-9);
    try std.testing.expect(!layout.isDefault(layout.state));

    // Window resize and reactivation use SplitView proportions and the saved
    // CenteredViewState ratios, respectively.
    try layout.layout(200, 20, 0, 0);
    try expectSizes(&layout, .{ 48, 104, 48 });
    try layout.activate(false);
    try layout.activate(true);
    try expectSizes(&layout, .{ 48, 104, 48 });

    // The right border follows the same symmetric drag contract.
    try layout.beginSashDrag(.right, 500, false);
    try layout.updateSashDrag(496, false);
    try layout.endSashDrag();
    try expectSizes(&layout, .{ 52, 96, 52 });
    try std.testing.expectEqual(@as(usize, 96), layout.state.target_width);

    // Clamp at the editor minimum while the margins stay symmetric.
    try layout.beginSashDrag(.left, 500, false);
    try layout.updateSashDrag(800, false);
    try layout.endSashDrag();
    try expectSizes(&layout, .{ 90, 20, 90 });

    // The sash reset restores the upstream default ratios.
    try layout.resetSash(.left);
    try std.testing.expect(layout.isDefault(layout.state));
    try expectSizes(&layout, .{ 38, 124, 38 });
}

test "CenteredViewLayout: Alt drags invert the centered layout sash behavior" {
    const allocator = std.testing.allocator;
    var view = FakeView{ .minimum_width = 20 };
    var layout = CenteredViewLayout.init(allocator, view.interface(), null);
    defer layout.deinit();

    try layout.layout(100, 20, 0, 0);
    try layout.activate(true);
    try expectSizes(&layout, .{ 19, 62, 19 });

    try layout.beginSashDrag(.left, 100, true);
    try layout.updateSashDrag(105, true);
    try layout.endSashDrag();
    try expectSizes(&layout, .{ 24, 57, 19 });
}

test "CenteredViewLayout: a deactivated view restores its full-area layout" {
    const allocator = std.testing.allocator;
    var view = FakeView{ .minimum_width = 20 };
    var layout = CenteredViewLayout.init(allocator, view.interface(), null);
    defer layout.deinit();

    try layout.layout(80, 20, 3, 4);
    try layout.activate(true);
    try std.testing.expect(view.last_left > 4);
    try std.testing.expect(view.last_width < 80);

    try layout.activate(false);
    try std.testing.expectEqual(@as(usize, 80), view.last_width);
    try std.testing.expectEqual(@as(f64, 4), view.last_left);
    try std.testing.expectEqual(@as(f64, 3), view.last_top);
    try std.testing.expectEqual(@as(f64, 20), view.last_height);
}

test "CenteredViewLayout: ratio rounding keeps odd-width margins balanced" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 80, 81, 101 }) |width| {
        var view = FakeView{ .minimum_width = 20 };
        var layout = CenteredViewLayout.init(allocator, view.interface(), null);
        defer layout.deinit();

        try layout.layout(@floatFromInt(width), 20, 0, 0);
        try layout.activate(true);
        const split = &layout.split_view.?;
        const left = split.getViewSize(0).?;
        const center = split.getViewSize(1).?;
        const right = split.getViewSize(2).?;
        try std.testing.expectEqual(width, left + center + right);
        try std.testing.expect(@max(left, right) - @min(left, right) <= 1);
        try std.testing.expectEqual(@as(usize, ui.cell.snap(view.last_left)), left);
        try std.testing.expectEqual(center, view.last_width);
    }
}
