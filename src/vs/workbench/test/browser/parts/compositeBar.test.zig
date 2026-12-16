// Counterpart of `src/vs/workbench/test/browser/parts/compositeBar.test.ts`.
// These terminal model cases exercise order, visibility and pinning.
// They do not cover the browser suite's pixel overflow calculations.
const std = @import("std");
const CompositeBarModel = @import("../../../browser/parts/compositeBar.zig").CompositeBarModel;

test "compositeBar: order, hide, show and move" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    try std.testing.expect(try model.add("problems", "Problems", 0, null));
    try std.testing.expect(try model.add("terminal", "Terminal", 3, null));
    try std.testing.expect(try model.add("output", "Output", 2, null));

    try std.testing.expectEqual(@as(usize, 3), model.items.items.len);
    try std.testing.expectEqualStrings("problems", model.items.items[0].id);
    try std.testing.expectEqualStrings("output", model.items.items[1].id);
    try std.testing.expectEqualStrings("terminal", model.items.items[2].id);

    try std.testing.expect(model.hide("output"));
    try std.testing.expect(!model.hide("output"));
    try std.testing.expect(model.show("output"));
    try std.testing.expect(!model.show("output"));

    try std.testing.expect(model.move("terminal", "problems"));
    try std.testing.expectEqualStrings("terminal", model.items.items[0].id);
    try std.testing.expect(model.setPinned("terminal", false));
    try std.testing.expect(!model.setPinned("terminal", false));

    try std.testing.expect(model.activate("terminal"));
    try std.testing.expectEqualStrings("terminal", model.activeItem().?.id);
    try std.testing.expect(!model.activate("terminal"));
    try std.testing.expect(model.deactivate());
    try std.testing.expect(model.activeItem() == null);

    const pinned = try model.pinnedItems(allocator);
    defer allocator.free(pinned);
    try std.testing.expectEqual(@as(usize, 2), pinned.len);
}

test "compositeBar: moveBefore matches CompositeBar.move index adjustment" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    _ = try model.add("a", "A", 0, null);
    _ = try model.add("b", "B", 1, null);
    _ = try model.add("c", "C", 2, null);
    _ = try model.add("d", "D", 3, null);

    // Drag A to the right half of B: the forward move lands after B.
    try std.testing.expect(model.moveBefore("a", "b", false));
    try std.testing.expectEqualStrings("b", model.items.items[0].id);
    try std.testing.expectEqualStrings("a", model.items.items[1].id);
    try std.testing.expectEqualStrings("c", model.items.items[2].id);
    try std.testing.expectEqualStrings("d", model.items.items[3].id);

    // Drag D to the left half of B: insert before B.
    try std.testing.expect(model.moveBefore("d", "b", true));
    try std.testing.expectEqualStrings("d", model.items.items[0].id);
    try std.testing.expectEqualStrings("b", model.items.items[1].id);
    try std.testing.expectEqualStrings("a", model.items.items[2].id);
    try std.testing.expectEqualStrings("c", model.items.items[3].id);

    // Drag B to the right half of C: the forward move lands after C.
    try std.testing.expect(model.moveBefore("b", "c", false));
    try std.testing.expectEqualStrings("d", model.items.items[0].id);
    try std.testing.expectEqualStrings("a", model.items.items[1].id);
    try std.testing.expectEqualStrings("c", model.items.items[2].id);
    try std.testing.expectEqualStrings("b", model.items.items[3].id);

    // Drag C before A: insert before A.
    try std.testing.expect(model.moveBefore("c", "a", true));
    try std.testing.expectEqualStrings("d", model.items.items[0].id);
    try std.testing.expectEqualStrings("c", model.items.items[1].id);
    try std.testing.expectEqualStrings("a", model.items.items[2].id);
    try std.testing.expectEqualStrings("b", model.items.items[3].id);

    // A no-op move leaves the order unchanged; moving pins the source.
    try std.testing.expect(!model.moveBefore("a", "b", true));
    try std.testing.expect(!model.moveBefore("a", "a", true));
    try std.testing.expect(model.findItemConst("a").?.pinned);
}

test "compositeBar: reorderByIds restores stored order and keeps unknown items" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    _ = try model.add("problems", "Problems", 0, null);
    _ = try model.add("output", "Output", 1, null);
    _ = try model.add("debug", "Debug Console", 2, null);
    _ = try model.add("terminal", "Terminal", 3, null);

    try std.testing.expect(try model.reorderByIds(&.{ "terminal", "debug", "missing", "problems" }));
    try std.testing.expectEqualStrings("terminal", model.items.items[0].id);
    try std.testing.expectEqualStrings("debug", model.items.items[1].id);
    try std.testing.expectEqualStrings("problems", model.items.items[2].id);
    // The unlisted container keeps its relative order at the tail.
    try std.testing.expectEqualStrings("output", model.items.items[3].id);
    try std.testing.expect(!try model.reorderByIds(&.{ "terminal", "debug", "problems", "output" }));
}

test "compositeBar: add updates an existing item in place" {
    const allocator = std.testing.allocator;
    var model = CompositeBarModel.init(allocator);
    defer model.deinit();

    _ = try model.add("terminal", "Terminal", 3, null);
    _ = try model.add("problems", "Problems", 0, null);
    try std.testing.expect(model.hide("terminal"));
    try std.testing.expect(try model.add("terminal", "Terminal (renamed)", 4, null));
    try std.testing.expectEqualStrings("problems", model.items.items[0].id);
    try std.testing.expectEqualStrings("terminal", model.items.items[1].id);
    try std.testing.expect(model.items.items[1].visible);
    try std.testing.expectEqualStrings("Terminal (renamed)", model.items.items[1].name);
    try std.testing.expect(!try model.add("terminal", "Terminal (renamed)", 4, null));
}

test "compositeBar: activity follows the matching action across moves and removal" {
    const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
    const Listener = struct {
        count: usize = 0,

        fn changed(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
        }
    };
    const allocator = std.testing.allocator;
    var service = ActivityService.init(allocator);
    defer service.deinit();
    var listener: Listener = .{};
    try service.showViewContainerActivity("search", .{ .id = "results", .badge = .{ .description = "10" } });
    {
        var model = CompositeBarModel.init(allocator);
        defer model.deinit();
        _ = try model.add("search", "Search", 1, null);
        try model.bindActivities(.{ .service = &service, .context = &listener, .changed = Listener.changed });
        try std.testing.expectEqualStrings("10", model.findItem("search").?.badge());
        _ = try model.add("scm", "Source Control", 2, null);
        try std.testing.expectEqual(2, service.on_did_change_activity.listenerCount());
        const initial = listener.count;
        try service.showGlobalActivity(.{ .id = "global", .badge = .{ .description = "!" } });
        try service.showViewContainerActivity("other", .{ .id = "other", .badge = .{ .description = "ignored" } });
        try std.testing.expectEqual(initial, listener.count);
        try std.testing.expect(try model.reorderByIds(&.{"scm"}));
        try service.setViewContainerActivity("search", .{ .id = "results", .badge = .{ .description = "21" } });
        try std.testing.expectEqual(initial + 1, listener.count);
        try std.testing.expectEqualStrings("21", model.items.items[1].badge());
        try std.testing.expectEqualStrings("", model.items.items[0].badge());
        service.removeActivity("search", "results");
        try std.testing.expectEqualStrings("", model.items.items[1].badge());
        try std.testing.expect(model.remove("search"));
        try std.testing.expectEqual(1, service.on_did_change_activity.listenerCount());
        try service.showViewContainerActivity("search", .{ .id = "results", .badge = .{ .description = "30" } });
        try std.testing.expectEqual(initial + 2, listener.count);
        _ = try model.add("search", "Search", 1, null);
        try std.testing.expectEqualStrings("30", model.findItem("search").?.badge());
    }
    try std.testing.expectEqual(0, service.on_did_change_activity.listenerCount());
}
