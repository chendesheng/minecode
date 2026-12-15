// Port of the layout cases in
// `src/vs/base/test/browser/ui/splitview/splitview.test.ts`, adapted to the
// portable `SplitViewState` and its callback-facing `SplitView` wrapper. DOM
// containers and sash widgets are not part of the state; tests that relied on
// them either drive the equivalent state change directly or are omitted.

const std = @import("std");
const splitview = @import("../../../../browser/ui/splitview/splitview.zig");

const State = splitview.SplitViewState;
const View = splitview.ViewItem;
const Sizing = splitview.Sizing;
const SashState = splitview.SashState;
const ViewSize = splitview.ViewSize;
const Split = splitview.SplitView(usize);
const HostView = splitview.IView(usize);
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

fn expectHostSizes(split: *const Split, expected: []const usize) !void {
    try std.testing.expectEqual(expected.len, split.length());
    for (expected, 0..) |size, index| {
        try std.testing.expectEqual(size, split.getViewSize(index).?);
    }
}

const LayoutCall = struct {
    size: usize,
    offset: usize,
    context: ?usize,
};

const TestView = struct {
    allocator: std.mem.Allocator,
    minimum_size: usize,
    maximum_size: usize,
    priority: splitview.LayoutPriority = .normal,
    proportional_layout: bool = true,
    path_independent_layout: bool = false,
    snap: bool = false,
    size: usize = 0,
    orthogonal_size: ?usize = null,
    layouts: std.array_list.Managed(LayoutCall),
    visible_events: std.array_list.Managed(bool),
    change: splitview.ChangeEmitter,
    visible_callback: ?*const fn (context: *anyopaque, visible: bool) anyerror!void = null,
    visible_context: ?*anyopaque = null,

    fn init(allocator: std.mem.Allocator, minimum_size: usize, maximum_size: usize) TestView {
        return .{
            .allocator = allocator,
            .minimum_size = minimum_size,
            .maximum_size = maximum_size,
            .layouts = std.array_list.Managed(LayoutCall).init(allocator),
            .visible_events = std.array_list.Managed(bool).init(allocator),
            .change = splitview.ChangeEmitter.init(allocator),
        };
    }

    fn deinit(self: *TestView) void {
        self.layouts.deinit();
        self.visible_events.deinit();
        self.change.deinit();
    }

    fn setMinimumSize(self: *TestView, size: usize) !void {
        self.minimum_size = size;
        try self.change.fire(null);
    }

    fn setMaximumSize(self: *TestView, size: usize) !void {
        self.maximum_size = size;
        try self.change.fire(null);
    }

    fn setSizeConstraints(self: *TestView, minimum_size: usize, maximum_size: usize) !void {
        self.minimum_size = minimum_size;
        self.maximum_size = maximum_size;
        try self.change.fire(null);
    }

    fn layout(self: *TestView, size: usize, offset: usize, context: ?usize) void {
        self.layouts.append(.{ .size = size, .offset = offset, .context = context }) catch @panic("test view layout log");
        self.size = size;
        self.orthogonal_size = context;
    }

    fn setVisible(self: *TestView, visible: bool) void {
        self.visible_events.append(visible) catch @panic("test view visibility log");
        if (self.visible_callback) |callback| {
            callback(self.visible_context.?, visible) catch @panic("test view visibility callback");
        }
    }

    fn interface(self: *TestView) HostView {
        return .{
            .context = self,
            .get_minimum_size = minimumSizeCallback,
            .get_maximum_size = maximumSizeCallback,
            .get_priority = priorityCallback,
            .get_proportional_layout = proportionalLayoutCallback,
            .get_path_independent_layout = pathIndependentLayoutCallback,
            .get_snap = snapCallback,
            .get_on_did_change = onDidChangeCallback,
            .layout_fn = layoutCallback,
            .set_visible = setVisibleCallback,
        };
    }

    fn minimumSizeCallback(context: *anyopaque) usize {
        const self: *TestView = @ptrCast(@alignCast(context));
        return self.minimum_size;
    }

    fn maximumSizeCallback(context: *anyopaque) usize {
        const self: *TestView = @ptrCast(@alignCast(context));
        return self.maximum_size;
    }

    fn priorityCallback(context: *anyopaque) splitview.LayoutPriority {
        const self: *TestView = @ptrCast(@alignCast(context));
        return self.priority;
    }

    fn proportionalLayoutCallback(context: *anyopaque) bool {
        const self: *TestView = @ptrCast(@alignCast(context));
        return self.proportional_layout;
    }

    fn pathIndependentLayoutCallback(context: *anyopaque) bool {
        const self: *TestView = @ptrCast(@alignCast(context));
        return self.path_independent_layout;
    }

    fn snapCallback(context: *anyopaque) bool {
        const self: *TestView = @ptrCast(@alignCast(context));
        return self.snap;
    }

    fn onDidChangeCallback(context: *anyopaque) *splitview.ChangeEmitter {
        const self: *TestView = @ptrCast(@alignCast(context));
        return &self.change;
    }

    fn layoutCallback(context: *anyopaque, size: usize, offset: usize, layout_context: ?usize) void {
        const self: *TestView = @ptrCast(@alignCast(context));
        self.layout(size, offset, layout_context);
    }

    fn setVisibleCallback(context: *anyopaque, visible: bool) void {
        const self: *TestView = @ptrCast(@alignCast(context));
        self.setVisible(visible);
    }
};

fn expectLayoutSizes(test_view: *const TestView, expected: []const usize) !void {
    try std.testing.expectEqual(expected.len, test_view.layouts.items.len);
    for (expected, test_view.layouts.items) |size, call| {
        try std.testing.expectEqual(size, call.size);
    }
}

fn clearLayouts(views: []TestView) void {
    for (views) |*test_view| test_view.layouts.clearRetainingCapacity();
}

fn activityBarVisibilityChanged(context: *anyopaque, visible: bool) anyerror!void {
    const activity_bar: *TestView = @ptrCast(@alignCast(context));
    const width: usize = if (visible) 10 else 12;
    try activity_bar.setSizeConstraints(width, width);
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

test "splitview host: calls view methods on addView and removeView" {
    const allocator = std.testing.allocator;
    var first = TestView.init(allocator, 20, 20);
    defer first.deinit();
    var second = TestView.init(allocator, 20, 20);
    defer second.deinit();
    var split = Split.init(allocator);
    defer split.deinit();

    try split.addView(first.interface(), .{ .fixed = 20 }, null, false);
    try std.testing.expectEqual(@as(usize, 20), first.size);
    try std.testing.expectEqual(@as(usize, 1), first.layouts.items.len);
    try std.testing.expectEqual(@as(usize, 20), first.layouts.items[0].size);
    try std.testing.expectEqual(@as(usize, 0), first.layouts.items[0].offset);

    try split.addView(second.interface(), .{ .fixed = 20 }, null, false);
    first.layouts.clearRetainingCapacity();
    second.layouts.clearRetainingCapacity();

    const removed = try split.removeView(0, null);
    try std.testing.expect(removed.context == @as(*anyopaque, @ptrCast(&first)));
    try expectLayoutSizes(&first, &.{});
    try expectLayoutSizes(&second, &.{20});
    try std.testing.expectEqual(@as(usize, 20), second.layouts.items[0].size);
    try std.testing.expectEqual(@as(usize, 0), second.layouts.items[0].offset);

    // Removal disposes the onDidChange subscription.
    try first.change.fire(null);
    try std.testing.expectEqual(@as(usize, 1), split.length());
}

test "splitview host: reacts to view min/max change events" {
    const allocator = std.testing.allocator;
    var view1 = TestView.init(allocator, 20, inf);
    defer view1.deinit();
    var view2 = TestView.init(allocator, 20, inf);
    defer view2.deinit();
    var view3 = TestView.init(allocator, 20, inf);
    defer view3.deinit();
    var split = Split.init(allocator);
    defer split.deinit();
    try split.layout(200, null);

    try split.addView(view1.interface(), .{ .fixed = 20 }, null, false);
    try split.addView(view2.interface(), .{ .fixed = 20 }, null, false);
    try split.addView(view3.interface(), .{ .fixed = 20 }, null, false);
    try expectHostSizes(&split, &.{ 160, 20, 20 });

    try view1.setMaximumSize(20);
    try expectHostSizes(&split, &.{ 20, 20, 160 });
    try std.testing.expectEqual(@as(usize, 20), view1.size);

    try view3.setMaximumSize(40);
    try expectHostSizes(&split, &.{ 20, 140, 40 });

    try view2.setMaximumSize(200);
    try expectHostSizes(&split, &.{ 20, 140, 40 });

    try view3.setMaximumSize(inf);
    try view3.setMinimumSize(100);
    try expectHostSizes(&split, &.{ 20, 80, 100 });
}

test "splitview host: onDidChange preferred size is applied" {
    const allocator = std.testing.allocator;
    var view1 = TestView.init(allocator, 20, inf);
    defer view1.deinit();
    var view2 = TestView.init(allocator, 20, inf);
    defer view2.deinit();
    var split = Split.init(allocator);
    defer split.deinit();
    try split.layout(200, null);

    try split.addView(view1.interface(), .distribute, null, false);
    try split.addView(view2.interface(), .distribute, null, false);
    try expectHostSizes(&split, &.{ 100, 100 });

    try view1.change.fire(150);
    try expectHostSizes(&split, &.{ 150, 50 });
    try std.testing.expectEqual(@as(usize, 150), view1.size);
    try std.testing.expectEqual(@as(usize, 50), view2.size);
}

test "splitview host: context propagates to views" {
    const allocator = std.testing.allocator;
    var view1 = TestView.init(allocator, 20, inf);
    defer view1.deinit();
    var view2 = TestView.init(allocator, 20, inf);
    defer view2.deinit();
    var view3 = TestView.init(allocator, 20, inf);
    defer view3.deinit();
    view3.priority = .low;
    var split = Split.init(allocator);
    defer split.deinit();
    try split.layout(200, null);

    try split.addView(view1.interface(), .distribute, null, false);
    try split.addView(view2.interface(), .distribute, null, false);
    try split.addView(view3.interface(), .distribute, null, false);

    try split.layout(200, 100);
    try std.testing.expectEqual(@as(?usize, 100), view1.orthogonal_size);
    try std.testing.expectEqual(@as(?usize, 100), view2.orthogonal_size);
    try std.testing.expectEqual(@as(?usize, 100), view3.orthogonal_size);
    try std.testing.expectEqual(@as(?usize, 100), split.layout_context);
    var expected_offset: usize = 0;
    for ([_]*const TestView{ &view1, &view2, &view3 }, 0..) |test_view, index| {
        try std.testing.expectEqual(@as(?usize, 100), test_view.layouts.items[test_view.layouts.items.len - 1].context);
        try std.testing.expectEqual(expected_offset, test_view.layouts.items[test_view.layouts.items.len - 1].offset);
        expected_offset += split.getViewSize(index).?;
    }
}

test "splitview host: path-independent views only receive final layouts" {
    const allocator = std.testing.allocator;
    for ([_]splitview.AddSizing{ .distribute, .{ .auto = 0 } }) |sizing| {
        var views: [3]TestView = undefined;
        for (&views) |*test_view| {
            test_view.* = TestView.init(allocator, 220, inf);
            test_view.path_independent_layout = true;
        }
        defer for (&views) |*test_view| test_view.deinit();

        var split = Split.init(allocator);
        defer split.deinit();
        try split.layout(1200, null);
        try split.addView(views[0].interface(), .{ .fixed = 1200 }, null, false);
        clearLayouts(views[0..]);

        try split.addView(views[1].interface(), sizing, null, false);
        try expectLayoutSizes(&views[0], &.{600});
        try expectLayoutSizes(&views[1], &.{600});
        try expectLayoutSizes(&views[2], &.{});
        clearLayouts(views[0..]);

        try split.addView(views[2].interface(), sizing, null, false);
        try expectLayoutSizes(&views[0], &.{400});
        try expectLayoutSizes(&views[1], &.{400});
        try expectLayoutSizes(&views[2], &.{400});
        clearLayouts(views[0..]);

        const remove_sizing: ?splitview.Sizing = switch (sizing) {
            .distribute => .distribute,
            .auto => |index| .{ .auto = index },
            else => unreachable,
        };
        _ = try split.removeView(2, remove_sizing);
        try expectLayoutSizes(&views[0], &.{600});
        try expectLayoutSizes(&views[1], &.{600});
        try expectLayoutSizes(&views[2], &.{});
        clearLayouts(views[0..]);

        try split.layout(600, null);
        try expectLayoutSizes(&views[0], &.{300});
        try expectLayoutSizes(&views[1], &.{300});
        try expectLayoutSizes(&views[2], &.{});
    }
}

test "splitview host: distribution retains intermediate layouts unless every view is path independent" {
    const allocator = std.testing.allocator;
    var first = TestView.init(allocator, 220, inf);
    defer first.deinit();
    var second = TestView.init(allocator, 220, inf);
    defer second.deinit();
    var split = Split.init(allocator);
    defer split.deinit();
    first.path_independent_layout = true;
    try split.layout(1200, null);
    try split.addView(first.interface(), .{ .fixed = 1200 }, null, false);
    first.layouts.clearRetainingCapacity();

    try split.addView(second.interface(), .distribute, null, false);
    try expectLayoutSizes(&first, &.{ 980, 600 });
    try expectLayoutSizes(&second, &.{ 220, 600 });
}

test "splitview host: skipLayout defers distributed view notifications" {
    const allocator = std.testing.allocator;
    var first = TestView.init(allocator, 20, inf);
    defer first.deinit();
    var second = TestView.init(allocator, 20, inf);
    defer second.deinit();
    var split = Split.init(allocator);
    defer split.deinit();
    try split.layout(200, null);
    try split.addView(first.interface(), .{ .fixed = 200 }, null, false);
    first.layouts.clearRetainingCapacity();

    try split.addView(second.interface(), .distribute, 1, true);
    try expectLayoutSizes(&first, &.{});
    try expectLayoutSizes(&second, &.{});

    try split.layout(200, null);
    try expectLayoutSizes(&first, &.{180});
    try expectLayoutSizes(&second, &.{20});
    try std.testing.expectEqual(@as(usize, 200), split.contentSize());
}

test "splitview host: synchronous setVisible callback keeps sibling constraints (#334167)" {
    const allocator = std.testing.allocator;
    var editor = TestView.init(allocator, 20, inf);
    defer editor.deinit();
    editor.priority = .high;
    var side_bar = TestView.init(allocator, 20, inf);
    defer side_bar.deinit();
    side_bar.priority = .low;
    var activity_bar = TestView.init(allocator, 10, 10);
    defer activity_bar.deinit();
    side_bar.visible_callback = activityBarVisibilityChanged;
    side_bar.visible_context = &activity_bar;
    var split = Split.init(allocator);
    defer split.deinit();
    split.state.proportional_layout = false;

    try split.layout(200, null);
    try split.addView(editor.interface(), .{ .fixed = 120 }, null, false);
    try split.addView(side_bar.interface(), .{ .fixed = 70 }, null, false);
    try split.addView(activity_bar.interface(), .{ .fixed = 10 }, null, false);
    try split.resizeView(1, 70);
    try expectHostSizes(&split, &.{ 120, 70, 10 });

    try split.setViewVisible(1, false);
    try expectHostSizes(&split, &.{ 188, 0, 12 });
    try std.testing.expectEqual(@as(usize, 1), side_bar.visible_events.items.len);
    try std.testing.expect(!side_bar.visible_events.items[0]);

    try split.setViewVisible(1, true);
    try expectHostSizes(&split, &.{ 120, 70, 10 });
    try std.testing.expectEqual(@as(usize, 2), side_bar.visible_events.items.len);
    try std.testing.expect(side_bar.visible_events.items[1]);
    try std.testing.expectEqual(@as(usize, 70), side_bar.size);
}
