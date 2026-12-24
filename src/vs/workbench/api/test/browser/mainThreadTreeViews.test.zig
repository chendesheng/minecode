// Regression for `src/vs/workbench/api/browser/mainThreadTreeViews.ts`:
// `$refresh` with an `itemsToRefreshByHandle` map refreshes those items instead
// of always replacing the root children.
const std = @import("std");
const tree = @import("../../../browser/parts/views/treeView.zig");
const mainThreadTreeViews = @import("../../browser/mainThreadTreeViews.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const Fixture = struct {
    root_requests: usize = 0,
    child_requests: usize = 0,
    change_count: usize = 0,

    fn hostChanged(context: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.change_count += 1;
    }

    fn activate(_: *anyopaque, _: []const u8) void {}

    fn requestChildren(context: *anyopaque, view: *tree.CustomTreeView, parent: ?[]const u8, completion: tree.Completion) anyerror!IDisposable {
        const self: *@This() = @ptrCast(@alignCast(context));
        var items: std.ArrayList(*tree.Item) = .empty;
        defer items.deinit(view.allocator);
        if (parent == null) {
            self.root_requests += 1;
            try items.append(view.allocator, try view.intern("a", .{ .label = "Alpha" }));
            try items.append(view.allocator, try view.intern("b", .{ .label = "Beta" }));
        } else {
            self.child_requests += 1;
        }
        const owned = try view.allocator.dupe(*tree.Item, items.items);
        completion.complete(completion.context, .{ .owned = owned });
        return IDisposable.none;
    }

    fn visibility(_: *anyopaque, _: *tree.CustomTreeView, _: bool) void {}
    fn selection(_: *anyopaque, _: *tree.CustomTreeView, _: ?[]const u8) void {}
    fn expansion(_: *anyopaque, _: *tree.CustomTreeView, _: []const u8, _: bool) void {}
    fn checkbox(_: *anyopaque, _: *tree.CustomTreeView, _: []const u8, _: bool) void {}
    fn execute(_: *anyopaque, _: *const tree.Item) void {}
};

test "MainThreadTreeViews: targeted refresh updates the item without reloading the root" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: Fixture = .{};
    const view = try tree.CustomTreeView.create(allocator, "fixture.tree", "Fixture", .{
        .context = &fixture,
        .activate = Fixture.activate,
        .changed = Fixture.hostChanged,
    });
    defer view.deinit();
    try view.setDataProvider(.{
        .context = &fixture,
        .request_children = Fixture.requestChildren,
        .visibility = Fixture.visibility,
        .selection = Fixture.selection,
        .expansion = Fixture.expansion,
        .checkbox = Fixture.checkbox,
        .execute = Fixture.execute,
    }, false);
    view.body_visible = true;
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 1), fixture.root_requests);
    const item = view.items.get("a") orelse return error.MissingTestItem;
    try std.testing.expectEqualStrings("Alpha", item.data.label);

    const updates = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"a\":{\"handle\":\"a\",\"label\":{\"label\":\"Alpha refreshed\"}}}",
        .{},
    );
    try mainThreadTreeViews.refreshItems(view, updates);
    try std.testing.expectEqualStrings("Alpha refreshed", item.data.label);
    try std.testing.expectEqual(@as(usize, 1), fixture.root_requests);
    try std.testing.expectEqual(@as(usize, 0), fixture.child_requests);
    try std.testing.expect(fixture.change_count > 0);

    // A map with no matching items behaves like upstream's empty refresh
    // result and falls back to refreshing the root.
    const stale = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"missing\":{\"handle\":\"missing\",\"label\":\"Missing\"}}",
        .{},
    );
    try mainThreadTreeViews.refreshItems(view, stale);
    try std.testing.expectEqual(@as(usize, 2), fixture.root_requests);
}
