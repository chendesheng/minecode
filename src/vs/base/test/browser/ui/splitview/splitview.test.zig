// Port of the layout cases in
// `src/vs/base/test/browser/ui/splitview/splitview.test.ts`, adapted to the
// portable `SplitViewState`. DOM containers, sash widgets and synchronous
// view callbacks are not part of the state; tests that relied on them either
// drive the equivalent state change directly or are omitted (see the report).

const std = @import("std");
const splitview = @import("../../../../browser/ui/splitview/splitview.zig");

const State = splitview.SplitViewState;
const View = splitview.ViewItem;
const Sizing = splitview.Sizing;
const SashState = splitview.SashState;
const ViewSize = splitview.ViewSize;
const inf = std.math.maxInt(usize);

fn view(minimum: usize, maximum: usize) View {
    return .{ .minimum = minimum, .maximum = maximum };
}

fn addFixed(split: *State, item: View, size: usize) !void {
    var added = item;
    added.size = size;
    try split.addView(added, null, null, false);
}

fn addSized(split: *State, item: View, sizing: Sizing) !void {
    try split.addView(item, sizing, null, false);
}

fn expectSizes(split: *const State, expected: []const usize) !void {
    try std.testing.expectEqual(expected.len, split.length());
    for (expected, 0..) |size, index| {
        try std.testing.expectEqual(size, split.getViewSize(index).?);
    }
}

test "splitview: stretches view to viewport" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();

    try split.layout(200);
    try addFixed(&split, view(20, inf), 20);
    try expectSizes(&split, &.{200});

    try split.layout(200);
    try expectSizes(&split, &.{200});
    try split.layout(100);
    try expectSizes(&split, &.{100});
    try split.layout(20);
    try expectSizes(&split, &.{20});
    try split.layout(10);
    try expectSizes(&split, &.{20});
    try split.layout(200);
    try expectSizes(&split, &.{200});
}

test "splitview: can resize views" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);

    try addFixed(&split, view(20, inf), 20);
    try addFixed(&split, view(20, inf), 20);
    try addFixed(&split, view(20, inf), 20);
    try expectSizes(&split, &.{ 160, 20, 20 });

    try split.resizeView(1, 40);
    try expectSizes(&split, &.{ 140, 40, 20 });

    try split.resizeView(0, 70);
    try expectSizes(&split, &.{ 70, 40, 90 });

    try split.resizeView(2, 40);
    try expectSizes(&split, &.{ 70, 90, 40 });
}

test "splitview: reacts to view changes" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);

    try addFixed(&split, view(20, inf), 20);
    try addFixed(&split, view(20, inf), 20);
    try addFixed(&split, view(20, inf), 20);
    try expectSizes(&split, &.{ 160, 20, 20 });

    split.view_items.items[0].maximum = 20;
    try split.onViewChange(0, null);
    try expectSizes(&split, &.{ 20, 20, 160 });

    split.view_items.items[2].maximum = 40;
    try split.onViewChange(2, null);
    try expectSizes(&split, &.{ 20, 140, 40 });

    split.view_items.items[1].maximum = 200;
    try split.onViewChange(1, null);
    try expectSizes(&split, &.{ 20, 140, 40 });

    split.view_items.items[2].maximum = inf;
    try split.onViewChange(2, null);
    split.view_items.items[2].minimum = 100;
    try split.onViewChange(2, null);
    try expectSizes(&split, &.{ 20, 80, 100 });
}

test "splitview: sashes are properly enabled/disabled" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try std.testing.expectEqual(SashState.enabled, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.enabled, split.sashStateAt(1).?);
    try std.testing.expectEqual(@as(?SashState, null), split.sashStateAt(2));

    try split.layout(60);
    try std.testing.expectEqual(SashState.disabled, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.disabled, split.sashStateAt(1).?);

    try split.layout(20);
    try std.testing.expectEqual(SashState.disabled, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.disabled, split.sashStateAt(1).?);

    try split.layout(200);
    try std.testing.expectEqual(SashState.enabled, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.enabled, split.sashStateAt(1).?);

    split.view_items.items[0].maximum = 20;
    try split.onViewChange(0, null);
    try std.testing.expectEqual(SashState.disabled, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.enabled, split.sashStateAt(1).?);

    split.view_items.items[1].maximum = 20;
    try split.onViewChange(1, null);
    try std.testing.expectEqual(SashState.disabled, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.disabled, split.sashStateAt(1).?);

    split.view_items.items[0].maximum = 300;
    try split.onViewChange(0, null);
    try std.testing.expectEqual(SashState.at_minimum, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.at_minimum, split.sashStateAt(1).?);

    split.view_items.items[1].maximum = 200;
    try split.onViewChange(1, null);
    try std.testing.expectEqual(SashState.at_minimum, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.at_minimum, split.sashStateAt(1).?);

    try split.resizeView(0, 40);
    try std.testing.expectEqual(SashState.enabled, split.sashStateAt(0).?);
    try std.testing.expectEqual(SashState.enabled, split.sashStateAt(1).?);
}

test "splitview: automatic size distribution" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{200});

    try addFixed(&split, view(20, inf), 50);
    try expectSizes(&split, &.{ 150, 50 });

    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{ 66, 66, 68 });

    _ = try split.removeView(1, .distribute);
    try expectSizes(&split, &.{ 100, 100 });
}

test "splitview: distributed additions preserve fixed, capped, hidden and prioritized sizes" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(1000);

    try addFixed(&split, view(100, 100), 100);
    try addFixed(&split, view(100, 200), 200);
    try addFixed(&split, .{ .minimum = 100, .maximum = inf, .priority = .high }, 700);
    try addSized(&split, view(100, inf), .{ .invisible = 250 });
    try addSized(&split, view(100, inf), .distribute);

    try expectSizes(&split, &.{ 100, 200, 400, 0, 300 });
    try std.testing.expect(!(try split.isViewVisible(3)));
    try std.testing.expectEqual(@as(?usize, 250), try split.getViewCachedVisibleSize(3));
    try std.testing.expectEqual(@as(usize, 1000), split.content_size);
}

test "splitview: skipLayout defers a distributed addition" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);
    try addFixed(&split, view(20, inf), 200);

    try split.addView(view(20, inf), .distribute, 1, true);
    try expectSizes(&split, &.{ 200, 20 });
    try std.testing.expectEqual(@as(usize, 200), split.content_size);

    try split.layout(200);
    try expectSizes(&split, &.{ 180, 20 });
    try std.testing.expectEqual(@as(usize, 200), split.content_size);
}

test "splitview: add views before layout" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();

    try addFixed(&split, view(20, inf), 100);
    try addFixed(&split, view(20, inf), 75);
    try addFixed(&split, view(20, inf), 25);
    try split.layout(200);
    try expectSizes(&split, &.{ 67, 67, 66 });
}

test "splitview: split sizing" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{200});

    try addSized(&split, view(20, inf), .{ .split = 0 });
    try expectSizes(&split, &.{ 100, 100 });

    try addSized(&split, view(20, inf), .{ .split = 1 });
    try expectSizes(&split, &.{ 100, 50, 50 });
}

test "splitview: split sizing 2" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{200});

    try addSized(&split, view(20, inf), .{ .split = 0 });
    try expectSizes(&split, &.{ 100, 100 });

    try addSized(&split, view(20, inf), .{ .split = 0 });
    try expectSizes(&split, &.{ 50, 100, 50 });
}

test "splitview: proportional layout" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{ 100, 100 });

    try split.layout(100);
    try expectSizes(&split, &.{ 50, 50 });
}

test "splitview: proportional layout keeps a fixed view within its bounds" {
    const allocator = std.testing.allocator;
    const descriptors = [_]splitview.ViewDescriptor{
        .{ .view = .{ .minimum = 30, .maximum = 30, .proportional_layout = false }, .size = 100 },
        .{ .view = view(20, inf), .size = 100 },
        .{ .view = view(20, inf), .size = 100 },
    };
    var split = try State.initWithDescriptor(allocator, 300, &descriptors);
    defer split.deinit();

    try split.layout(300);
    try expectSizes(&split, &.{ 30, 135, 135 });
    try split.layout(600);
    try expectSizes(&split, &.{ 30, 285, 285 });
}

test "splitview: disable proportional layout" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    split.proportional_layout = false;
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{ 100, 100 });

    try split.layout(100);
    try expectSizes(&split, &.{ 80, 20 });
}

test "splitview: high layout priority" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    split.proportional_layout = false;
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, .{ .minimum = 20, .maximum = inf, .priority = .high }, .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{ 66, 68, 66 });

    try split.layout(180);
    try expectSizes(&split, &.{ 66, 48, 66 });

    try split.layout(124);
    try expectSizes(&split, &.{ 66, 20, 38 });

    try split.layout(60);
    try expectSizes(&split, &.{ 20, 20, 20 });

    try split.layout(200);
    try expectSizes(&split, &.{ 20, 160, 20 });
}

test "splitview: low layout priority" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    split.proportional_layout = false;
    try split.layout(200);

    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, .{ .minimum = 20, .maximum = inf, .priority = .low }, .distribute);
    try expectSizes(&split, &.{ 66, 68, 66 });

    try split.layout(180);
    try expectSizes(&split, &.{ 66, 48, 66 });

    try split.layout(132);
    try expectSizes(&split, &.{ 46, 20, 66 });

    try split.layout(60);
    try expectSizes(&split, &.{ 20, 20, 20 });

    try split.layout(200);
    try expectSizes(&split, &.{ 20, 160, 20 });
}

test "splitview: view constraint change while a sibling is toggled does not squeeze that sibling (#334167)" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    split.proportional_layout = false;
    try split.layout(200);

    try addFixed(&split, .{ .minimum = 20, .maximum = inf, .priority = .high }, 120);
    try addFixed(&split, .{ .minimum = 20, .maximum = inf, .priority = .low }, 70);
    try addFixed(&split, view(10, 10), 10);
    try split.resizeView(1, 70);
    try expectSizes(&split, &.{ 120, 70, 10 });

    // Upstream the visibility callback synchronously changes the activity bar
    // size constraints. With no callbacks in this state, apply that change
    // immediately after the visibility update.
    try split.setViewVisible(1, false);
    split.view_items.items[2].minimum = 12;
    split.view_items.items[2].maximum = 12;
    try split.onViewChange(2, null);
    try expectSizes(&split, &.{ 188, 0, 12 });

    try split.setViewVisible(1, true);
    split.view_items.items[2].minimum = 10;
    split.view_items.items[2].maximum = 10;
    try split.onViewChange(2, null);
    try expectSizes(&split, &.{ 120, 70, 10 });
}

test "splitview: visibility caches and restores the view size within bounds" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(300);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try expectSizes(&split, &.{ 100, 100, 100 });

    try split.setViewVisible(1, false);
    try expectSizes(&split, &.{ 100, 0, 200 });
    try std.testing.expect(!(try split.isViewVisible(1)));
    try std.testing.expectEqual(@as(?usize, 100), try split.getViewCachedVisibleSize(1));

    try split.setViewVisible(1, true);
    try expectSizes(&split, &.{ 100, 100, 100 });
    try std.testing.expect(try split.isViewVisible(1));
    try std.testing.expectEqual(@as(?usize, null), try split.getViewCachedVisibleSize(1));

    try split.setViewVisible(1, false);
    split.view_items.items[1].maximum = 50;
    try split.setViewVisible(1, true);
    try expectSizes(&split, &.{ 100, 50, 150 });

    try std.testing.expectError(error.OutOfBounds, split.isViewVisible(3));
    try std.testing.expectError(error.OutOfBounds, split.setViewVisible(3, false));
    try std.testing.expectError(error.OutOfBounds, split.getViewCachedVisibleSize(3));
}

test "splitview: moveView, swapViews and removeAllViews preserve view order" {
    const allocator = std.testing.allocator;
    const descriptors = [_]splitview.ViewDescriptor{
        .{ .view = .{ .minimum = 10, .maximum = inf, .size = 50 }, .size = 50 },
        .{ .view = .{ .minimum = 20, .maximum = inf, .size = 100 }, .size = 100 },
        .{ .view = .{ .minimum = 30, .maximum = inf, .size = 150 }, .size = 150 },
    };
    var split = try State.initWithDescriptor(allocator, 300, &descriptors);
    defer split.deinit();
    try split.layout(300);
    try expectSizes(&split, &.{ 50, 100, 150 });

    try split.moveView(0, 2);
    try std.testing.expectEqual(@as(usize, 20), split.view_items.items[0].minimum);
    try std.testing.expectEqual(@as(usize, 30), split.view_items.items[1].minimum);
    try std.testing.expectEqual(@as(usize, 10), split.view_items.items[2].minimum);
    try expectSizes(&split, &.{ 100, 150, 50 });
    try std.testing.expectEqual(@as(usize, 300), split.content_size);

    try split.swapViews(0, 2);
    try std.testing.expectEqual(@as(usize, 10), split.view_items.items[0].minimum);
    try std.testing.expectEqual(@as(usize, 30), split.view_items.items[1].minimum);
    try std.testing.expectEqual(@as(usize, 20), split.view_items.items[2].minimum);
    try expectSizes(&split, &.{ 100, 150, 50 });
    try std.testing.expectEqual(@as(usize, 300), split.content_size);

    try split.moveView(1, 0);
    try expectSizes(&split, &.{ 150, 100, 50 });

    try split.removeAllViews();
    try std.testing.expectEqual(@as(usize, 0), split.length());
    try std.testing.expectEqual(@as(usize, 0), split.content_size);
}

test "splitview: moveView keeps a hidden view hidden" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(300);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);

    try split.setViewVisible(1, false);
    try expectSizes(&split, &.{ 100, 0, 200 });
    try split.moveView(1, 2);

    try expectSizes(&split, &.{ 100, 200, 0 });
    try std.testing.expect(!(try split.isViewVisible(2)));
    try std.testing.expectEqual(@as(?usize, 100), try split.getViewCachedVisibleSize(2));

    try split.setViewVisible(2, true);
    try expectSizes(&split, &.{ 100, 100, 100 });
}

test "splitview: removeView sizing splits or distributes the freed space" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(300);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);

    _ = try split.removeView(0, .{ .split = 1 });
    try expectSizes(&split, &.{ 200, 100 });

    var auto_split = State.init(allocator);
    defer auto_split.deinit();
    try auto_split.layout(300);
    try addFixed(&auto_split, view(20, inf), 200);
    try addFixed(&auto_split, view(20, inf), 100);
    try expectSizes(&auto_split, &.{ 200, 100 });
    _ = try auto_split.removeView(1, .{ .auto = 0 });
    try expectSizes(&auto_split, &.{300});
}

test "splitview: auto sizing uses split when sizes are not distributed" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(300);
    try addFixed(&split, view(20, inf), 200);
    try addFixed(&split, view(20, inf), 100);

    try addSized(&split, view(20, inf), .{ .auto = 0 });
    try expectSizes(&split, &.{ 100, 100, 100 });
}

test "splitview: distributeEmptySpace follows priority order" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(300);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);

    split.size = 360;
    try split.distributeEmptySpace(2);
    try expectSizes(&split, &.{ 100, 160, 100 });

    split.view_items.items[0].size = 100;
    split.view_items.items[1].size = 100;
    split.view_items.items[2].size = 100;
    split.view_items.items[2].priority = .high;
    try split.distributeEmptySpace(null);
    try expectSizes(&split, &.{ 100, 100, 160 });

    split.view_items.items[0].size = 100;
    split.view_items.items[1].size = 100;
    split.view_items.items[2].size = 100;
    split.view_items.items[2].priority = .low;
    try split.distributeEmptySpace(null);
    try expectSizes(&split, &.{ 100, 160, 100 });
}

test "splitview: layoutRects exposes offsets for terminal layout" {
    const allocator = std.testing.allocator;
    var split = State.init(allocator);
    defer split.deinit();
    try split.layout(300);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);
    try addSized(&split, view(20, inf), .distribute);

    var rects: [3]State.ViewLayout = undefined;
    try std.testing.expectEqual(@as(usize, 3), split.layoutRects(&rects));
    for ([_]State.ViewLayout{
        .{ .offset = 0, .size = 100 },
        .{ .offset = 100, .size = 100 },
        .{ .offset = 200, .size = 100 },
    }, rects) |expected, actual| {
        try std.testing.expectEqual(expected.offset, actual.offset);
        try std.testing.expectEqual(expected.size, actual.size);
    }
    try std.testing.expectEqual(@as(?usize, 0), split.getViewOffset(0));
    try std.testing.expectEqual(@as(?usize, 200), split.getViewOffset(2));
    try std.testing.expectEqual(@as(?usize, null), split.getViewOffset(3));
}

test "splitview: two-view sash helpers retain upstream behavior" {
    const before = ViewSize{ .size = 100, .minimum = 20, .maximum = 200 };
    const after = ViewSize{ .size = 100, .minimum = 20, .maximum = 200 };
    try std.testing.expectEqual(SashState.enabled, splitview.sashState(.{ before, after }));
    try std.testing.expectEqual(SashState.at_minimum, splitview.sashState(.{
        .{ .size = 20, .minimum = 20, .maximum = 200 },
        after,
    }));

    const drag = splitview.SashDragState.onSashStart(100, .{ before, after });
    try std.testing.expectEqual([2]usize{ 150, 50 }, drag.onSashChange(150, .{ before, after }));
    try std.testing.expectEqual([2]usize{ 180, 20 }, drag.onSashChange(300, .{ before, after }));
}
